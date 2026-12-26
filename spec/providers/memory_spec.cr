require "../spec_helper"

describe VFS::MemoryProvider do
  describe "chown behavior" do
    it "allows chown but does nothing (no-op)" do
      provider = VFS::MemoryProvider.new
      provider.write("/file.txt", "content")
      # Should not raise - chown is a no-op for memory filesystem
      provider.chown("/file.txt", 1000, 1000)
      provider.exists?("/file.txt").should be_true
    end
  end

  describe "resource quotas" do
    it "enforces max_file_size" do
      vfs = VFS.memory(max_file_size: 10_i64)
      vfs.file.write("/ok.txt", "0123456789")
      vfs.file.read("/ok.txt").should eq("0123456789")

      expect_raises(IO::Error, /quota/) do
        vfs.file.write("/too_big.txt", "01234567890")
      end
    end

    it "enforces max_total_bytes and reclaims space on delete" do
      vfs = VFS.memory(max_total_bytes: 16_i64)
      vfs.file.write("/a.txt", "12345678")
      vfs.file.write("/b.txt", "12345678")

      expect_raises(IO::Error, /quota/) do
        vfs.file.write("/c.txt", "x")
      end

      vfs.file.delete("/a.txt")
      vfs.file.write("/c.txt", "12345678")
      vfs.file.read("/c.txt").should eq("12345678")
    end

    it "enforces max_entries" do
      # Root "/" already counts as 1 entry
      vfs = VFS.memory(max_entries: 3)
      vfs.file.write("/a.txt", "a")
      vfs.file.write("/b.txt", "b")

      expect_raises(IO::Error, /quota/) do
        vfs.file.write("/c.txt", "c")
      end
    end

    it "says which limit it was as the operating system does" do
      vfs = VFS.memory(max_file_size: 10_i64, max_total_bytes: 16_i64, max_entries: 3)
      expect_raises(IO::Error) { vfs.file.write("/a", "01234567890") }.os_error.should eq(Errno::EFBIG)
      vfs.file.write("/a", "0123456789")
      expect_raises(IO::Error) { vfs.file.write("/b", "0123456789") }.os_error.should eq(Errno::ENOSPC)
      vfs.file.write("/b", "")
      expect_raises(IO::Error) { vfs.file.write("/c", "") }.os_error.should eq(Errno::ENOSPC)
    end
  end

  describe "quotas and open handles" do
    it "counts a deleted file until its last handle is closed" do
      provider = VFS::MemoryProvider.new(max_total_bytes: 10_i64)
      provider.write("/file", "12345678")
      first = provider.open("/file", "r+")
      second = provider.open("/file", "r")
      provider.link("/file", "/hard")
      provider.delete_file("/file")
      provider.delete_file("/hard")
      provider.total_bytes.should eq(8)
      first.seek(8)
      expect_raises(IO::Error, /quota/) { first.print("123") }
      first.print("90")
      first.close
      first.close
      provider.total_bytes.should eq(10)
      second.gets_to_end.should eq("1234567890")
      second.close
      provider.total_bytes.should eq(0)
    end

    it "raises as soon as a write exceeds a quota and keeps what was written" do
      provider = VFS::MemoryProvider.new(max_file_size: 4_i64)
      io = provider.open("/file", "w").as(VFS::MemoryHandle)
      io.print("1234")
      expect_raises(IO::Error, /quota/) { io.print("5") }
      expect_raises(IO::Error, /quota/) { io.truncate(5) }
      io.truncate(2)
      io.close
      provider.read("/file").should eq("12")
      provider.total_bytes.should eq(2)
    end

    it "does not try to allocate absurd sizes" do
      provider = VFS::MemoryProvider.new
      io = provider.open("/file", "w").as(VFS::MemoryHandle)
      expect_raises(IO::Error, /too large/) { io.truncate(Int64::MAX) }
      io.seek(Int64::MAX - 1)
      expect_raises(IO::Error, /too large/) { io.print("x") }
      io.close
      provider.total_bytes.should eq(0)
    end

    it "accounts exactly for concurrent writers" do
      provider = VFS::MemoryProvider.new
      done = Channel(Nil).new
      8.times do |index|
        spawn do
          io = provider.open("/shared", "a")
          other = provider.open("/#{index}", "w")
          100.times { io.write_byte(index.to_u8); other.write_byte(1_u8); Fiber.yield }
          io.close
          other.close
          done.send(nil)
        end
      end
      8.times { done.receive }
      provider.total_bytes.should eq(1600)
      provider.read("/shared").bytes.tally.should eq((0..7).to_h { |index| {index.to_u8, 100} })
      provider.children("/").each { |name| provider.delete_file("/#{name}") }
      provider.total_bytes.should eq(0)
    end
  end

  describe "handles" do
    it "reports use after closing, bad positions and bad sizes" do
      provider = VFS::MemoryProvider.new
      io = provider.open("/file", "w+").as(VFS::MemoryHandle)
      expect_raises(ArgumentError) { io.seek(-1) }
      expect_raises(ArgumentError) { io.truncate(-1) }
      io.print("one\ntwo\n")
      io.seek(-4, IO::Seek::End)
      io.gets.should eq("two")
      io.seek(-4, IO::Seek::Current)
      io.gets(2).should eq("tw")
      io.tell.should eq(6)
      io.pos = 0
      io.each_line.to_a.should eq(["one", "two"])
      io.size.should eq(8)
      io.path.should eq("/file")
      io.close
      io.closed?.should be_true
      expect_raises(IO::Error) { io.read_byte }
      expect_raises(IO::Error) { io.print("x") }
      expect_raises(IO::Error) { io.flush }
      expect_raises(IO::Error) { io.rewind }
    end

    it "reads lines that are longer than its buffer" do
      provider = VFS::MemoryProvider.new
      lines = [1, 1023, 1024, 1025, 5000].map { |size| "ä" * size }
      provider.write("/file", lines.join('\n'))
      provider.read_lines("/file").should eq(lines)
    end

    it "clears what a truncated file contained" do
      provider = VFS::MemoryProvider.new
      {100, 60, 10, 0}.each do |size|
        provider.write("/file", "x" * 100)
        io = provider.open("/file", "r+").as(VFS::MemoryHandle)
        io.truncate(size)
        io.truncate(100)
        io.close
        provider.read("/file").should eq("x" * size + "\0" * (100 - size))
      end
    end
  end

  describe "conflicts between files, links and directories" do
    it "never replaces one kind of entry with another" do
      provider = VFS::MemoryProvider.new
      provider.mkdir("/dir", File::Permissions.new(0o755))
      provider.write("/file", "content")
      provider.symlink("file", "/link")

      expect_raises(File::Error, /directory/) { provider.open("/dir", "w") }
      expect_raises(File::Error, /directory/) { provider.rename("/file", "/dir") }
      expect_raises(File::Error, /directory/) { provider.rename("/link", "/dir") }
      expect_raises(File::Error, /directory/) { provider.rename("/dir", "/file") }
      expect_raises(File::NotFoundError) { provider.write("/file/below", "") }
      {"/dir", "/file", "/link"}.each do |path|
        expect_raises(File::AlreadyExistsError) { provider.mkdir(path, File::Permissions.new(0o755)) }
        expect_raises(File::AlreadyExistsError) { provider.link("/file", path) }
        expect_raises(File::AlreadyExistsError) { provider.symlink("x", path) }
      end
      provider.read("/link").should eq("content")
      provider.children("/").sort!.should eq(["dir", "file", "link"])
    end
  end

  describe "binary modes, read-only handles, seek, flush, and truncate" do
    it "supports binary mode flags (rb, wb, ab, r+b, w+b, a+b)" do
      vfs = VFS.memory
      vfs.file.open("/bin.dat", "wb", &.write(Bytes[0, 1, 2, 3]))
      vfs.file.open("/bin.dat", "ab", &.write(Bytes[4, 5]))

      vfs.file.open("/bin.dat", "rb") do |file|
        buf = Bytes.new(6)
        file.read_fully(buf)
        buf.should eq(Bytes[0, 1, 2, 3, 4, 5])
      end

      vfs.file.open("/bin.dat", "r+b") do |file|
        file.seek(2)
        file.write(Bytes[99])
        file.rewind
        file.pos.should eq(0)
        buf = Bytes.new(6)
        file.read_fully(buf)
        buf.should eq(Bytes[0, 1, 99, 3, 4, 5])
      end
    end

    it "opens the live file read-only for 'r' mode" do
      vfs = VFS.memory
      vfs.file.write("/shared.txt", "original")

      reader = vfs.file.open("/shared.txt", "r")
      vfs.file.write("/shared.txt", "mutated!")

      reader.gets_to_end.should eq("mutated!")
      expect_raises(IO::Error) do
        reader.write("nope".to_slice)
      end
      reader.close
    end

    it "supports flush, seek, pos, tell, rewind, and truncate on VirtualFile" do
      vfs = VFS.memory
      file = vfs.file.open("/edit.txt", "w+")
      file.print("hello world")
      file.flush
      # Flush should sync immediately before close
      vfs.file.read("/edit.txt").should eq("hello world")

      file.tell.should eq(11)
      file.truncate(5)
      vfs.file.read("/edit.txt").should eq("hello")

      file.truncate(8)
      file.close
      vfs.file.read("/edit.txt").bytes.should eq("hello".bytes + [0_u8, 0_u8, 0_u8])
    end
  end

  describe "symlinks, directory rename, tempfile, and temp_directory" do
    it "writes through symlinks to the resolved target" do
      vfs = VFS.memory
      vfs.file.write("/target.txt", "old")
      vfs.file.symlink("/target.txt", "/link.txt")

      vfs.file.write("/link.txt", "new")
      vfs.file.symlink?("/link.txt").should be_true
      vfs.file.read("/target.txt").should eq("new")
      vfs.file.read("/link.txt").should eq("new")
    end

    it "renames directories with all nested contents and handles self-rename" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/src/sub")
      vfs.file.write("/src/a.txt", "A")
      vfs.file.write("/src/sub/b.txt", "B")

      vfs.file.rename("/src", "/src") # no-op
      vfs.file.read("/src/a.txt").should eq("A")

      vfs.file.rename("/src", "/dst")
      vfs.dir.exists?("/src").should be_false
      vfs.dir.exists?("/dst").should be_true
      vfs.file.read("/dst/a.txt").should eq("A")
      vfs.file.read("/dst/sub/b.txt").should eq("B")
    end

    it "registers /tmp in root directory children and returns exact tempfile path" do
      vfs = VFS.memory
      tmp_dir = vfs.dir.tempdir
      tmp_dir.should eq("/tmp")
      vfs.dir.children("/").should contain("tmp")
      vfs.dir.children("/tmp").should be_empty

      tf = vfs.file.tempfile("mem_", ".txt")
      tf.print("hello tmp")
      tf.close
      vfs.file.exists?(tf.path).should be_true
      vfs.file.read(tf.path).should eq("hello tmp")
    end
  end

  describe "fiber concurrency safety" do
    it "handles concurrent RWLock reads and writes across fibers" do
      vfs = VFS.memory
      done = Channel(Nil).new

      8.times do |writer_idx|
        spawn do
          20.times do |i|
            vfs.file.write("/file_#{writer_idx}_#{i}.txt", "val_#{writer_idx}_#{i}")
          end
          done.send(nil)
        end
      end

      8.times do |reader_idx|
        spawn do
          20.times do |i|
            vfs.dir.children("/")
            vfs.file.info?("/file_#{reader_idx}_#{i}.txt")
          end
          done.send(nil)
        end
      end

      16.times { done.receive }
      vfs.file.read("/file_7_19.txt").should eq("val_7_19")
    end

    it "isolates current_dir per fiber during DirProxy#cd" do
      vfs = VFS.memory
      vfs.dir.mkdir("/dir_a")
      vfs.dir.mkdir("/dir_b")

      ch = Channel(Tuple(String, String)).new

      spawn do
        vfs.dir.cd("/dir_a") do
          Fiber.yield
          ch.send({"a", vfs.dir.current})
        end
      end

      spawn do
        vfs.dir.cd("/dir_b") do
          Fiber.yield
          ch.send({"b", vfs.dir.current})
        end
      end

      results = [ch.receive, ch.receive].to_h
      results["a"].should eq("/dir_a")
      results["b"].should eq("/dir_b")
      vfs.dir.current.should eq("/")
    end

    it "isolates VFS::Context.with_vfs per fiber" do
      fs1 = VFS.memory
      fs2 = VFS.memory
      fs1.file.write("/who.txt", "fs1")
      fs2.file.write("/who.txt", "fs2")

      ch = Channel(Tuple(Int32, String)).new

      spawn do
        VFS::Context.with_vfs(fs1) do
          Fiber.yield
          current = VFS::Context.current_vfs? || raise "expected current_vfs"
          ch.send({1, current.file.read("/who.txt")})
        end
      end

      spawn do
        VFS::Context.with_vfs(fs2) do
          Fiber.yield
          current = VFS::Context.current_vfs? || raise "expected current_vfs"
          ch.send({2, current.file.read("/who.txt")})
        end
      end

      results = [ch.receive, ch.receive].to_h
      results[1].should eq("fs1")
      results[2].should eq("fs2")
      VFS::Context.current_vfs?.should be_nil
    end
  end
end
