require "./spec_helper"

# Advanced tests for provider functionality covering critical gaps
describe "Provider Advanced Tests" do
  describe "file operations" do
    describe "File.new via FileSystem" do
      it "works like File.open for reading" do
        fs = VFS.memory
        fs.file.write("/test.txt", "content")

        file = fs.file.new("/test.txt", "r")
        file.gets_to_end.should eq("content")
        file.close
      end

      it "works like File.open for writing" do
        fs = VFS.memory

        file = fs.file.new("/test.txt", "w")
        file << "new content"
        file.close

        fs.file.read("/test.txt").should eq("new content")
      end
    end
  end

  describe "directory operations" do
    describe "Dir#pos, pos=, and tell" do
      it "supports reading position" do
        fs = VFS.memory
        fs.dir.mkdir("/dir", File::Permissions.new(0o755))
        fs.file.write("/dir/file1.txt", "a")
        fs.file.write("/dir/file2.txt", "b")

        dir = fs.dir.open("/dir")
        dir.pos.should eq(0)
        dir.read # Read first entry (.)
        dir.pos.should eq(1)
        dir.close
      end

      it "supports setting position" do
        fs = VFS.memory
        fs.dir.mkdir("/dir", File::Permissions.new(0o755))
        fs.file.write("/dir/file1.txt", "a")

        dir = fs.dir.open("/dir")
        dir.read # Read first entry
        dir.read # Read second entry

        # Reset to beginning
        dir.pos = 0
        dir.pos.should eq(0)

        # First read should be "." again
        entry = dir.read
        entry.should eq(".")
        dir.close
      end

      it "tell returns current position" do
        fs = VFS.memory
        fs.dir.mkdir("/dir", File::Permissions.new(0o755))

        dir = fs.dir.open("/dir")
        dir.tell.should eq(0)
        dir.read
        dir.tell.should eq(1)
        dir.close
      end

      it "clamps position to valid range" do
        fs = VFS.memory
        fs.dir.mkdir("/dir", File::Permissions.new(0o755))

        dir = fs.dir.open("/dir")
        entries = dir.entries

        # Try to set beyond end
        dir.pos = 1000
        dir.pos.should eq(entries.size)

        # Try to set negative (should clamp to 0)
        dir.pos = -5
        dir.pos.should eq(0)

        dir.close
      end
    end
  end

  describe "realpath edge cases" do
    it "resolves chain of symlinks (A→B→C) with LocalProvider" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_realpath_chain_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        target = Path.new(test_path, "target.txt")
        link1 = Path.new(test_path, "link1.txt")
        link2 = Path.new(test_path, "link2.txt")
        link3 = Path.new(test_path, "link3.txt")

        File.write(target, "content")
        File.symlink(target, link1)
        File.symlink(link1, link2)
        File.symlink(link2, link3)

        # Should resolve through entire chain
        result = provider.realpath(link3)
        result.should eq(target.to_s)
      ensure
        FileUtils.rm_rf(test_path)
      end
    end

    it "detects circular symlinks and raises error" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_realpath_circular_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        link1 = Path.new(test_path, "link1.txt")
        link2 = Path.new(test_path, "link2.txt")

        # Create circular symlinks: link1 → link2 → link1
        File.symlink(link2, link1)
        File.symlink(link1, link2)

        expect_raises(File::Error, /Too many levels|symbolic links/) do
          provider.realpath(link1)
        end
      ensure
        FileUtils.rm_rf(test_path)
      end
    end

    it "handles relative symlinks with LocalProvider" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_realpath_relative_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        subdir = Path.new(test_path, "subdir")
        Dir.mkdir(subdir)

        target = Path.new(test_path, "target.txt")
        link = Path.new(subdir, "link.txt")

        File.write(target, "content")
        # Create relative symlink: subdir/link.txt → ../target.txt
        File.symlink("../target.txt", link)

        result = provider.realpath(link)
        # The result should resolve to the target (may need normalization)
        Path.new(result).normalize.to_s.should eq(target.to_s)
      ensure
        FileUtils.rm_rf(test_path)
      end
    end

    it "enforces max depth to prevent infinite loops" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_realpath_depth_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        # Create a very long chain
        links = (0..50).map { |i| Path.new(test_path, "link#{i}.txt") }
        target = Path.new(test_path, "target.txt")
        File.write(target, "content")

        # Create chain: link0 → link1 → link2 → ... → target
        File.symlink(target, links.last)
        (links.size - 2).downto(0) do |i|
          File.symlink(links[i + 1], links[i])
        end

        # Should raise due to max depth (40 by default)
        expect_raises(File::Error, /Too many levels|symbolic links/) do
          provider.realpath(links.first)
        end
      ensure
        FileUtils.rm_rf(test_path)
      end
    end
  end

  describe "file locking edge cases" do
    it "supports non-blocking lock attempt when lock held" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_lock_nonblock_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        file_path = Path.new(test_path, "locktest.txt")
        File.write(file_path, "content")

        # Open file twice
        handle1 = provider.open(file_path, "r")
        handle2 = provider.open(file_path, "r")

        # Lock with first handle
        provider.flock_exclusive(file_path, handle1, blocking: true)

        # Non-blocking lock with second handle should fail
        expect_raises(IO::Error) do
          provider.flock_shared(file_path, handle2, blocking: false)
        end

        provider.flock_unlock(file_path, handle1)
        handle1.close
        handle2.close
      ensure
        FileUtils.rm_rf(test_path)
      end
    end

    it "allows shared locks concurrently" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_lock_shared_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        file_path = Path.new(test_path, "locktest.txt")
        File.write(file_path, "content")

        handle1 = provider.open(file_path, "r")
        handle2 = provider.open(file_path, "r")

        # Both should be able to acquire shared lock
        provider.flock_shared(file_path, handle1, blocking: true)
        provider.flock_shared(file_path, handle2, blocking: true)

        provider.flock_unlock(file_path, handle1)
        provider.flock_unlock(file_path, handle2)
        handle1.close
        handle2.close
      ensure
        FileUtils.rm_rf(test_path)
      end
    end

    it "prevents shared lock when exclusive lock held" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_lock_conflict_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        file_path = Path.new(test_path, "locktest.txt")
        File.write(file_path, "content")

        handle1 = provider.open(file_path, "r+")
        handle2 = provider.open(file_path, "r")

        # Acquire exclusive lock
        provider.flock_exclusive(file_path, handle1, blocking: true)

        # Shared lock should fail (non-blocking)
        expect_raises(IO::Error) do
          provider.flock_shared(file_path, handle2, blocking: false)
        end

        provider.flock_unlock(file_path, handle1)
        handle1.close
        handle2.close
      ensure
        FileUtils.rm_rf(test_path)
      end
    end

    it "handles unlock without error on LocalProvider" do
      provider = VFS::LocalProvider.new
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_lock_unlock_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        file_path = Path.new(test_path, "locktest.txt")
        File.write(file_path, "content")

        handle = provider.open(file_path, "r")

        # Lock and unlock
        provider.flock_shared(file_path, handle, blocking: true)
        provider.flock_unlock(file_path, handle)

        # Multiple unlocks should not raise
        provider.flock_unlock(file_path, handle)

        handle.close
      ensure
        FileUtils.rm_rf(test_path)
      end
    end

    it "raises NotImplementedError on MemoryProvider" do
      provider = VFS::MemoryProvider.new
      provider.write("/test.txt", "content")
      handle = provider.open("/test.txt", "r")

      expect_raises(NotImplementedError, /locking/) do
        provider.flock_exclusive("/test.txt", handle)
      end

      expect_raises(NotImplementedError, /locking/) do
        provider.flock_shared("/test.txt", handle)
      end

      expect_raises(NotImplementedError, /locking/) do
        provider.flock_unlock("/test.txt", handle)
      end

      handle.close
    end
  end

  describe "ZipProvider flush edge cases" do
    it "handles flush with no modifications" do
      tempdir = Dir.tempdir
      zip_path = Path.new(tempdir, "vfs_zip_nomod_#{Time.utc.to_unix_ms}.zip")

      begin
        # Create a zip file with initial content
        Compress::Zip::Writer.open(zip_path) do |zip|
          zip.add("test.txt", IO::Memory.new("initial"))
        end

        # Open as read-write
        io = File.open(zip_path, "r+")
        provider = VFS::ZipProvider.new(io, readonly: false)

        # Read without modifying
        content = provider.read("/test.txt")
        content.should eq("initial")

        # Flush should work even without changes
        provider.flush

        io.close
      ensure
        File.delete(zip_path) if File.exists?(zip_path)
      end
    end

    it "handles flush with pending time changes only" do
      tempdir = Dir.tempdir
      zip_path = Path.new(tempdir, "vfs_zip_times_#{Time.utc.to_unix_ms}.zip")

      begin
        # Create initial zip
        Compress::Zip::Writer.open(zip_path) do |zip|
          zip.add("test.txt", IO::Memory.new("content"))
        end

        io = File.open(zip_path, "r+")
        provider = VFS::ZipProvider.new(io, readonly: false)

        # Change only times
        time = Time.utc(2020, 1, 1)
        provider.utime("/test.txt", time, time)

        # Flush should handle time-only changes
        provider.flush

        io.close
      ensure
        File.delete(zip_path) if File.exists?(zip_path)
      end
    end

    it "flushes on close when modified" do
      tempdir = Dir.tempdir
      zip_path = Path.new(tempdir, "vfs_zip_close_#{Time.utc.to_unix_ms}.zip")

      begin
        # Create initial zip
        Compress::Zip::Writer.open(zip_path) do |zip|
          zip.add("initial.txt", IO::Memory.new("data"))
        end

        io = File.open(zip_path, "r+")
        provider = VFS::ZipProvider.new(io, readonly: false)

        # Make a change
        provider.write("/new.txt", "new content")

        # Close should flush pending changes
        provider.close
        io.close unless io.closed?

        # Reopen and verify change was persisted
        io2 = File.open(zip_path, "r")
        provider2 = VFS::ZipProvider.new(io2, readonly: true)
        provider2.exists?("/new.txt").should be_true
        provider2.read("/new.txt").should eq("new content")
        io2.close
      ensure
        File.delete(zip_path) if File.exists?(zip_path)
      end
    end
  end

  describe "concurrency tests" do
    it "handles simultaneous reads to different files (MemoryProvider)" do
      provider = VFS::MemoryProvider.new
      provider.write("/file1.txt", "content1")
      provider.write("/file2.txt", "content2")
      provider.write("/file3.txt", "content3")

      results = Channel(String).new

      # Spawn multiple fibers reading different files
      3.times do |i|
        spawn do
          content = provider.read("/file#{i + 1}.txt")
          results.send(content)
        end
      end

      # Collect results
      collected = 3.times.map { results.receive }.to_a.sort
      collected.should eq(["content1", "content2", "content3"])
    end

    it "handles read while write operations (MemoryProvider)" do
      provider = VFS::MemoryProvider.new
      provider.write("/shared.txt", "initial")

      read_results = Channel(String).new
      write_done = Channel(Nil).new

      # Reader fiber
      spawn do
        10.times do
          content = provider.read("/shared.txt")
          read_results.send(content)
          Fiber.yield
        end
      end

      # Writer fiber
      spawn do
        5.times do |i|
          provider.write("/shared.txt", "update#{i}")
          Fiber.yield
        end
        write_done.send(nil)
      end

      # Wait for writer to complete
      write_done.receive

      # All reads should complete without error
      # (Some might see old content, some new - that's okay for this test)
      10.times do
        result = read_results.receive
        result.should_not be_nil
      end
    end

    it "handles concurrent directory operations (MemoryProvider)" do
      provider = VFS::MemoryProvider.new
      provider.mkdir("/concurrent", File::Permissions.new(0o755))

      done = Channel(Nil).new

      # Multiple fibers creating files
      10.times do |i|
        spawn do
          provider.write("/concurrent/file#{i}.txt", "data#{i}")
          done.send(nil)
        end
      end

      # Wait for all to complete
      10.times { done.receive }

      # Verify all files exist
      children = provider.children("/concurrent")
      children.size.should eq(10)
      10.times do |i|
        children.should contain("file#{i}.txt")
      end
    end
  end
end
