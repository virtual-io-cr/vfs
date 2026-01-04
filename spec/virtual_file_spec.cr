require "./spec_helper"

describe VFS::VirtualFile do
  describe "IO operations" do
    it "writes and reads content" do
      vfs = VFS.memory
      file = vfs.file.open("/test.txt", "w")
      file.print("hello")
      file.close

      file = vfs.file.open("/test.txt", "r")
      content = file.gets_to_end
      file.close

      content.should eq("hello")
    end

    it "uses puts for line-oriented output" do
      vfs = VFS.memory
      file = vfs.file.open("/lines.txt", "w")
      file.puts("line1")
      file.puts("line2")
      file.close

      content = vfs.file.read("/lines.txt")
      content.should eq("line1\nline2\n")
    end

    it "uses gets for line-oriented input" do
      vfs = VFS.memory
      vfs.file.write("/input.txt", "first\nsecond\nthird")

      file = vfs.file.open("/input.txt", "r")
      file.gets.should eq("first")
      file.gets.should eq("second")
      file.gets.should eq("third")
      file.gets.should be_nil
      file.close
    end

    it "reads with gets_to_end" do
      vfs = VFS.memory
      vfs.file.write("/all.txt", "all content here")

      file = vfs.file.open("/all.txt", "r")
      content = file.gets_to_end
      file.close

      content.should eq("all content here")
    end

    it "writes bytes" do
      vfs = VFS.memory
      file = vfs.file.open("/bytes.bin", "w")
      file.write(Bytes[1, 2, 3, 4, 5])
      file.close

      file = vfs.file.open("/bytes.bin", "r")
      buffer = Bytes.new(5)
      file.read(buffer)
      file.close

      buffer.should eq(Bytes[1, 2, 3, 4, 5])
    end

    it "checks if closed" do
      vfs = VFS.memory
      file = vfs.file.open("/test.txt", "w")
      file.closed?.should be_false
      file.close
      file.closed?.should be_true
    end

    it "flushes content" do
      vfs = VFS.memory
      file = vfs.file.open("/flush.txt", "w")
      file.print("data")
      file.flush # Should not raise
      file.close
    end
  end

  describe "file properties" do
    it "provides path" do
      vfs = VFS.memory
      file = vfs.file.open("/known_path.txt", "w")
      file.path.should eq("/known_path.txt")
      file.close
    end

    it "provides file info" do
      vfs = VFS.memory
      vfs.file.write("/info.txt", "test")
      file = vfs.file.open("/info.txt", "r")
      info = file.info
      info.type.file?.should be_true
      info.size.should eq(4)
      file.close
    end

    it "provides size" do
      vfs = VFS.memory
      vfs.file.write("/sized.txt", "12345")
      file = vfs.file.open("/sized.txt", "r")
      file.size.should eq(5)
      file.close
    end
  end

  describe "file modification operations" do
    it "deletes file" do
      vfs = VFS.memory
      vfs.file.write("/delete_via_handle.txt", "")
      file = vfs.file.open("/delete_via_handle.txt", "r")
      file.delete
      vfs.file.exists?("/delete_via_handle.txt").should be_false
    end

    it "renames file" do
      vfs = VFS.memory
      vfs.file.write("/old_name.txt", "content")
      file = vfs.file.open("/old_name.txt", "r")
      new_path = file.rename("/new_name.txt")
      file.close

      vfs.file.exists?("/old_name.txt").should be_false
      vfs.file.exists?("/new_name.txt").should be_true
      new_path.should eq("/new_name.txt")
    end

    it "changes permissions" do
      vfs = VFS.memory
      vfs.file.write("/perms.txt", "")
      file = vfs.file.open("/perms.txt", "r")
      file.chmod(0o755)
      info = vfs.file.info("/perms.txt")
      info.permissions.should eq(File::Permissions.new(0o755))
      file.close
    end

    it "updates timestamps" do
      vfs = VFS.memory
      vfs.file.write("/time.txt", "")
      file = vfs.file.open("/time.txt", "r")
      time = Time.utc(2020, 1, 1)
      file.utime(time, time)
      info = vfs.file.info("/time.txt")
      info.modification_time.should eq(time)
      file.close
    end
  end

  describe "with block form" do
    it "automatically closes file" do
      vfs = VFS.memory

      file_ref = nil
      vfs.file.open("/auto_close.txt", "w") do |file|
        file_ref = file
        file.puts("test")
        file.closed?.should be_false
      end

      raise "File ref not set" unless file_ref
      file_ref.closed?.should be_true
      vfs.file.read("/auto_close.txt").should eq("test\n")
    end

    it "closes file even on exception" do
      vfs = VFS.memory

      file_ref = nil
      expect_raises(Exception) do
        vfs.file.open("/error_close.txt", "w") do |file|
          file_ref = file
          raise Exception.new("test error")
        end
      end

      raise "File ref not set" unless file_ref
      file_ref.closed?.should be_true
    end
  end

  describe "append mode" do
    it "appends to existing content" do
      vfs = VFS.memory
      vfs.file.write("/append.txt", "first\n")

      file = vfs.file.open("/append.txt", "a")
      file.puts("second")
      file.close

      vfs.file.read("/append.txt").should eq("first\nsecond\n")
    end

    it "creates file if not exists" do
      vfs = VFS.memory
      file = vfs.file.open("/new_append.txt", "a")
      file.puts("content")
      file.close

      vfs.file.exists?("/new_append.txt").should be_true
    end
  end

  describe "read-write modes" do
    it "supports r+ mode" do
      vfs = VFS.memory
      vfs.file.write("/rplus.txt", "original")

      file = vfs.file.open("/rplus.txt", "r+")
      file.gets_to_end.should eq("original")
      file.close
    end

    it "supports w+ mode" do
      vfs = VFS.memory
      file = vfs.file.open("/wplus.txt", "w+")
      file.puts("test")
      file.close

      vfs.file.read("/wplus.txt").should eq("test\n")
    end

    it "supports a+ mode" do
      vfs = VFS.memory
      vfs.file.write("/aplus.txt", "first\n")

      file = vfs.file.open("/aplus.txt", "a+")
      file.puts("second")
      file.close

      vfs.file.read("/aplus.txt").should eq("first\nsecond\n")
    end
  end
end
