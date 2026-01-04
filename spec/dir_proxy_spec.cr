require "./spec_helper"

describe VFS::DirProxy do
  describe "with memory filesystem" do
    it "creates directories" do
      vfs = VFS.memory
      vfs.dir.mkdir("/testdir")
      vfs.dir.exists?("/testdir").should be_true
    end

    it "creates directories with specific permissions" do
      vfs = VFS.memory
      vfs.dir.mkdir("/testdir", 0o755)
      vfs.dir.exists?("/testdir").should be_true
    end

    it "creates nested directories with mkdir_p" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/a/b/c")
      vfs.dir.exists?("/a").should be_true
      vfs.dir.exists?("/a/b").should be_true
      vfs.dir.exists?("/a/b/c").should be_true
    end

    it "deletes empty directories" do
      vfs = VFS.memory
      vfs.dir.mkdir("/removeme")
      vfs.dir.delete("/removeme")
      vfs.dir.exists?("/removeme").should be_false
    end

    it "deletes directories with rmdir" do
      vfs = VFS.memory
      vfs.dir.mkdir("/rmdir")
      vfs.dir.rmdir("/rmdir")
      vfs.dir.exists?("/rmdir").should be_false
    end

    it "deletes directories with delete?" do
      vfs = VFS.memory
      vfs.dir.mkdir("/exists")
      vfs.dir.delete?("/exists").should be_true
      vfs.dir.delete?("/missing").should be_false
    end

    it "checks if directory is empty" do
      vfs = VFS.memory
      vfs.dir.mkdir("/empty")
      vfs.dir.mkdir("/full")
      vfs.file.write("/full/file.txt", "")
      vfs.dir.empty?("/empty").should be_true
      vfs.dir.empty?("/full").should be_false
    end

    it "lists directory entries" do
      vfs = VFS.memory
      vfs.dir.mkdir("/list")
      vfs.file.write("/list/a.txt", "")
      vfs.file.write("/list/b.txt", "")
      entries = vfs.dir.entries("/list")
      entries.should contain(".")
      entries.should contain("..")
      entries.should contain("a.txt")
      entries.should contain("b.txt")
    end

    it "lists directory children without dots" do
      vfs = VFS.memory
      vfs.dir.mkdir("/children")
      vfs.file.write("/children/file.txt", "")
      children = vfs.dir.children("/children")
      children.should_not contain(".")
      children.should_not contain("..")
      children.should contain("file.txt")
    end

    it "iterates entries with each" do
      vfs = VFS.memory
      vfs.dir.mkdir("/each")
      vfs.file.write("/each/x.txt", "")
      result = [] of String
      vfs.dir.each("/each") { |entry| result << entry }
      result.should contain("x.txt")
    end

    it "iterates children with each_child" do
      vfs = VFS.memory
      vfs.dir.mkdir("/each_child")
      vfs.file.write("/each_child/y.txt", "")
      result = [] of String
      vfs.dir.each_child("/each_child") { |child| result << child }
      result.should contain("y.txt")
      result.should_not contain(".")
      result.should_not contain("..")
    end

    it "opens directory with block" do
      vfs = VFS.memory
      vfs.dir.mkdir("/opendir")
      vfs.file.write("/opendir/file.txt", "")
      result = [] of String
      vfs.dir.open("/opendir") do |dir|
        dir.each { |entry| result << entry }
      end
      result.should contain("file.txt")
    end

    it "opens directory without block" do
      vfs = VFS.memory
      vfs.dir.mkdir("/opendir2")
      vfs.file.write("/opendir2/file.txt", "")
      dir = vfs.dir.open("/opendir2")
      entries = dir.to_a
      dir.close
      entries.should contain("file.txt")
    end

    it "gets directory info" do
      vfs = VFS.memory
      vfs.dir.mkdir("/infodir")
      info = vfs.dir.info("/infodir")
      info.type.directory?.should be_true
    end
  end

  describe "glob operations" do
    it "globs files with pattern" do
      vfs = VFS.memory
      vfs.file.write("/a.txt", "")
      vfs.file.write("/b.txt", "")
      vfs.file.write("/c.cr", "")
      results = vfs.dir.glob("/*.txt")
      results.should contain("/a.txt")
      results.should contain("/b.txt")
      results.should_not contain("/c.cr")
    end

    it "globs with multiple patterns" do
      vfs = VFS.memory
      vfs.file.write("/file.txt", "")
      vfs.file.write("/file.cr", "")
      vfs.file.write("/file.md", "")
      results = vfs.dir.glob("/*.txt", "/*.cr")
      results.should contain("/file.txt")
      results.should contain("/file.cr")
      results.should_not contain("/file.md")
    end

    it "globs with ** recursive pattern" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/a/b/c")
      vfs.file.write("/a/file1.txt", "")
      vfs.file.write("/a/b/file2.txt", "")
      vfs.file.write("/a/b/c/file3.txt", "")
      results = vfs.dir.glob("/**/*.txt")
      results.should contain("/a/file1.txt")
      results.should contain("/a/b/file2.txt")
      results.should contain("/a/b/c/file3.txt")
    end

    it "globs with block" do
      vfs = VFS.memory
      vfs.file.write("/x.txt", "")
      vfs.file.write("/y.txt", "")
      result = [] of String
      vfs.dir.glob("/*.txt") { |path| result << path }
      result.should contain("/x.txt")
      result.should contain("/y.txt")
    end

    it "globs with [] operator" do
      vfs = VFS.memory
      vfs.file.write("/test.txt", "")
      results = vfs.dir["/*.txt"]
      results.should contain("/test.txt")
    end

    it "globs relative to current directory" do
      vfs = VFS.memory
      vfs.dir.mkdir("/work")
      vfs.dir.cd("/work")
      vfs.file.write("/work/local.txt", "")
      results = vfs.dir.glob("*.txt")
      results.any?(&.ends_with?("local.txt")).should be_true
    end
  end

  describe "current directory operations" do
    it "gets current directory" do
      vfs = VFS.memory
      vfs.dir.current.should eq("/")
    end

    it "changes directory with cd" do
      vfs = VFS.memory
      vfs.dir.mkdir("/newdir")
      vfs.dir.cd("/newdir")
      vfs.dir.current.should eq("/newdir")
    end

    it "changes directory with block" do
      vfs = VFS.memory
      vfs.dir.mkdir("/tempdir")
      original = vfs.dir.current
      result = vfs.dir.cd("/tempdir") do
        vfs.dir.current.should eq("/tempdir")
        "done"
      end
      result.should eq("done")
      vfs.dir.current.should eq(original)
    end

    it "restores directory even on exception" do
      vfs = VFS.memory
      vfs.dir.mkdir("/errordir")
      original = vfs.dir.current
      expect_raises(Exception) do
        vfs.dir.cd("/errordir") do
          raise Exception.new("test error")
        end
      end
      vfs.dir.current.should eq(original)
    end
  end

  describe "temporary directory" do
    it "provides temp directory" do
      vfs = VFS.memory
      tempdir = vfs.dir.tempdir
      tempdir.should_not be_empty
      vfs.dir.exists?(tempdir).should be_true
    end
  end

  describe "with virtual cwd" do
    it "creates directories relative to cwd" do
      vfs = VFS.memory
      vfs.dir.mkdir("/work")
      vfs.dir.cd("/work")
      vfs.dir.mkdir("subdir")
      vfs.dir.exists?("/work/subdir").should be_true
    end

    it "lists entries relative to cwd" do
      vfs = VFS.memory
      vfs.dir.mkdir("/list")
      vfs.dir.cd("/list")
      vfs.file.write("/list/file.txt", "")
      children = vfs.dir.children(".")
      children.should contain("file.txt")
    end
  end
end
