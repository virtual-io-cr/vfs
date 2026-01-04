require "./spec_helper"

describe VFS::FileProxy do
  describe "with memory filesystem" do
    it "reads and writes files" do
      vfs = VFS.memory
      vfs.file.write("/test.txt", "hello")
      vfs.file.read("/test.txt").should eq("hello")
    end

    it "opens files with block" do
      vfs = VFS.memory
      vfs.file.open("/test.txt", "w") do |file|
        file.puts "line1"
        file.puts "line2"
      end
      content = vfs.file.read("/test.txt")
      content.should eq("line1\nline2\n")
    end

    it "opens files without block" do
      vfs = VFS.memory
      file = vfs.file.open("/test.txt", "w")
      file.puts "content"
      file.close
      vfs.file.read("/test.txt").should eq("content\n")
    end

    it "checks file existence" do
      vfs = VFS.memory
      vfs.file.exists?("/missing.txt").should be_false
      vfs.file.write("/exists.txt", "")
      vfs.file.exists?("/exists.txt").should be_true
    end

    it "checks if path is file" do
      vfs = VFS.memory
      vfs.file.write("/file.txt", "")
      vfs.dir.mkdir("/dir")
      vfs.file.file?("/file.txt").should be_true
      vfs.file.file?("/dir").should be_false
    end

    it "checks if path is directory" do
      vfs = VFS.memory
      vfs.file.write("/file.txt", "")
      vfs.dir.mkdir("/dir")
      vfs.file.directory?("/file.txt").should be_false
      vfs.file.directory?("/dir").should be_true
    end

    it "deletes files" do
      vfs = VFS.memory
      vfs.file.write("/delete.txt", "")
      vfs.file.exists?("/delete.txt").should be_true
      vfs.file.delete("/delete.txt")
      vfs.file.exists?("/delete.txt").should be_false
    end

    it "deletes files with delete?" do
      vfs = VFS.memory
      vfs.file.write("/exists.txt", "")
      vfs.file.delete?("/exists.txt").should be_true
      vfs.file.delete?("/missing.txt").should be_false
    end

    it "renames files" do
      vfs = VFS.memory
      vfs.file.write("/old.txt", "content")
      vfs.file.rename("/old.txt", "/new.txt")
      vfs.file.exists?("/old.txt").should be_false
      vfs.file.read("/new.txt").should eq("content")
    end

    it "copies files" do
      vfs = VFS.memory
      vfs.file.write("/source.txt", "data")
      vfs.file.copy("/source.txt", "/dest.txt")
      vfs.file.read("/source.txt").should eq("data")
      vfs.file.read("/dest.txt").should eq("data")
    end

    it "gets file size" do
      vfs = VFS.memory
      vfs.file.write("/sized.txt", "12345")
      vfs.file.size("/sized.txt").should eq(5)
    end

    it "checks if file is empty" do
      vfs = VFS.memory
      vfs.file.write("/empty.txt", "")
      vfs.file.write("/full.txt", "x")
      vfs.file.empty?("/empty.txt").should be_true
      vfs.file.empty?("/full.txt").should be_false
    end

    it "gets file info" do
      vfs = VFS.memory
      vfs.file.write("/info.txt", "test")
      info = vfs.file.info("/info.txt")
      info.type.file?.should be_true
      info.size.should eq(4)
    end

    it "gets file info?" do
      vfs = VFS.memory
      vfs.file.info?("/missing.txt").should be_nil
      vfs.file.write("/exists.txt", "")
      vfs.file.info?("/exists.txt").should_not be_nil
    end

    it "reads lines" do
      vfs = VFS.memory
      vfs.file.write("/lines.txt", "a\nb\nc")
      lines = vfs.file.read_lines("/lines.txt")
      lines.should eq(["a", "b", "c"])
    end

    it "iterates lines with each_line" do
      vfs = VFS.memory
      vfs.file.write("/lines.txt", "x\ny\nz")
      result = [] of String
      vfs.file.each_line("/lines.txt") { |line| result << line }
      result.should eq(["x", "y", "z"])
    end

    it "touches files" do
      vfs = VFS.memory
      vfs.file.exists?("/touch.txt").should be_false
      vfs.file.touch("/touch.txt")
      vfs.file.exists?("/touch.txt").should be_true
    end

    it "changes permissions" do
      vfs = VFS.memory
      vfs.file.write("/perms.txt", "")
      vfs.file.chmod("/perms.txt", 0o755)
      info = vfs.file.info("/perms.txt")
      info.permissions.should eq(File::Permissions.new(0o755))
    end

    it "updates file times" do
      vfs = VFS.memory
      vfs.file.write("/time.txt", "")
      time = Time.utc(2020, 1, 1)
      vfs.file.utime(time, time, "/time.txt")
      info = vfs.file.info("/time.txt")
      info.modification_time.should eq(time)
    end
  end

  describe "path operations" do
    it "gets basename" do
      vfs = VFS.memory
      vfs.file.basename("/path/to/file.txt").should eq("file.txt")
      vfs.file.basename("/path/to/file.txt", ".txt").should eq("file")
    end

    it "gets dirname" do
      vfs = VFS.memory
      vfs.file.dirname("/path/to/file.txt").should eq("/path/to")
    end

    it "gets extname" do
      vfs = VFS.memory
      vfs.file.extname("/path/to/file.txt").should eq(".txt")
      vfs.file.extname("/path/to/file").should eq("")
    end

    it "joins paths" do
      vfs = VFS.memory
      vfs.file.join("a", "b", "c").should eq("a/b/c")
      vfs.file.join("/root", "sub", "file.txt").should eq("/root/sub/file.txt")
    end

    it "expands paths" do
      vfs = VFS.memory
      vfs.file.expand_path("file.txt").should eq("/file.txt")
      vfs.file.expand_path("./file.txt").should eq("/file.txt")
      vfs.file.expand_path("../file.txt").should eq("/file.txt")
    end

    it "expands paths relative to directory" do
      vfs = VFS.memory
      expanded = vfs.file.expand_path("file.txt", "/some/dir")
      expanded.should eq("/some/dir/file.txt")
    end

    it "matches patterns" do
      vfs = VFS.memory
      vfs.file.match?("*.txt", "file.txt").should be_true
      vfs.file.match?("*.txt", "file.cr").should be_false
    end
  end

  describe "with virtual cwd" do
    it "resolves relative paths against virtual cwd" do
      vfs = VFS.memory
      vfs.dir.mkdir("/work")
      vfs.dir.cd("/work")
      vfs.file.write("file.txt", "relative")
      vfs.file.exists?("/work/file.txt").should be_true
      vfs.file.read("file.txt").should eq("relative")
    end

    it "resolves absolute paths regardless of cwd" do
      vfs = VFS.memory
      vfs.dir.mkdir("/other")
      vfs.dir.cd("/other")
      vfs.file.write("/root_file.txt", "absolute")
      vfs.file.read("/root_file.txt").should eq("absolute")
    end
  end
end
