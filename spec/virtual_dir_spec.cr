require "./spec_helper"

describe VFS::VirtualDir do
  describe "basic operations" do
    it "provides path" do
      vfs = VFS.memory
      vfs.dir.mkdir("/testdir")
      dir = vfs.dir.open("/testdir")
      dir.path.should eq("/testdir")
      dir.close
    end

    it "reads entries" do
      vfs = VFS.memory
      vfs.dir.mkdir("/readdir")
      vfs.file.write("/readdir/file.txt", "")

      dir = vfs.dir.open("/readdir")
      entry = dir.read
      entry.should_not be_nil
      dir.close
    end

    it "checks if closed" do
      vfs = VFS.memory
      vfs.dir.mkdir("/closedir")
      dir = vfs.dir.open("/closedir")
      dir.closed?.should be_false
      dir.close
      dir.closed?.should be_true
    end

    it "rewinds to beginning" do
      vfs = VFS.memory
      vfs.dir.mkdir("/rewinddir")
      vfs.file.write("/rewinddir/a.txt", "")
      vfs.file.write("/rewinddir/b.txt", "")

      dir = vfs.dir.open("/rewinddir")
      first_pass = [] of String
      while entry = dir.read
        first_pass << entry
      end

      dir.rewind

      second_pass = [] of String
      while entry = dir.read
        second_pass << entry
      end
      dir.close

      first_pass.should eq(second_pass)
    end

    it "gets directory info" do
      vfs = VFS.memory
      vfs.dir.mkdir("/infodir")
      dir = vfs.dir.open("/infodir")
      info = dir.info
      info.type.directory?.should be_true
      dir.close
    end
  end

  describe "enumeration" do
    it "iterates entries with each" do
      vfs = VFS.memory
      vfs.dir.mkdir("/eachdir")
      vfs.file.write("/eachdir/x.txt", "")
      vfs.file.write("/eachdir/y.txt", "")

      dir = vfs.dir.open("/eachdir")
      entries = [] of String
      dir.each { |entry| entries << entry }
      dir.close

      entries.should contain(".")
      entries.should contain("..")
      entries.should contain("x.txt")
      entries.should contain("y.txt")
    end

    it "iterates children without dots" do
      vfs = VFS.memory
      vfs.dir.mkdir("/childdir")
      vfs.file.write("/childdir/file.txt", "")

      dir = vfs.dir.open("/childdir")
      children = [] of String
      dir.each_child { |child| children << child }
      dir.close

      children.should contain("file.txt")
      children.should_not contain(".")
      children.should_not contain("..")
    end

    it "provides iterator" do
      vfs = VFS.memory
      vfs.dir.mkdir("/iterdir")
      vfs.file.write("/iterdir/a.txt", "")
      vfs.file.write("/iterdir/b.txt", "")

      dir = vfs.dir.open("/iterdir")
      iter = dir.each
      entries = iter.to_a
      dir.close

      entries.size.should be > 0
    end

    it "provides child iterator" do
      vfs = VFS.memory
      vfs.dir.mkdir("/childiterdir")
      vfs.file.write("/childiterdir/file.txt", "")

      dir = vfs.dir.open("/childiterdir")
      iter = dir.each_child
      children = iter.to_a
      dir.close

      children.should contain("file.txt")
      children.should_not contain(".")
    end

    it "converts to array" do
      vfs = VFS.memory
      vfs.dir.mkdir("/arraydir")
      vfs.file.write("/arraydir/f1.txt", "")
      vfs.file.write("/arraydir/f2.txt", "")

      dir = vfs.dir.open("/arraydir")
      entries = dir.to_a
      dir.close

      entries.should contain("f1.txt")
      entries.should contain("f2.txt")
    end

    it "provides entries method" do
      vfs = VFS.memory
      vfs.dir.mkdir("/entriesdir")
      vfs.file.write("/entriesdir/entry.txt", "")

      dir = vfs.dir.open("/entriesdir")
      entries = dir.entries
      dir.close

      entries.should contain("entry.txt")
      entries.should contain(".")
      entries.should contain("..")
    end

    it "provides children method" do
      vfs = VFS.memory
      vfs.dir.mkdir("/childrendir")
      vfs.file.write("/childrendir/child.txt", "")

      dir = vfs.dir.open("/childrendir")
      children = dir.children
      dir.close

      children.should contain("child.txt")
      children.should_not contain(".")
      children.should_not contain("..")
    end
  end

  describe "with block form" do
    it "automatically closes directory" do
      vfs = VFS.memory
      vfs.dir.mkdir("/autoclose")
      vfs.file.write("/autoclose/file.txt", "")

      dir_ref = nil
      vfs.dir.open("/autoclose") do |dir|
        dir_ref = dir
        dir.closed?.should be_false
        dir.children.should contain("file.txt")
      end

      raise "Dir ref not set" unless dir_ref
      dir_ref.closed?.should be_true
    end

    it "closes directory even on exception" do
      vfs = VFS.memory
      vfs.dir.mkdir("/errordir")

      dir_ref = nil
      expect_raises(Exception) do
        vfs.dir.open("/errordir") do |dir|
          dir_ref = dir
          raise Exception.new("test error")
        end
      end

      raise "Dir ref not set" unless dir_ref
      dir_ref.closed?.should be_true
    end
  end

  describe "nested directories" do
    it "iterates nested directory structure" do
      vfs = VFS.memory
      vfs.dir.mkdir_p("/parent/child/grandchild")
      vfs.file.write("/parent/file1.txt", "")
      vfs.file.write("/parent/child/file2.txt", "")

      dir = vfs.dir.open("/parent")
      entries = dir.children
      dir.close

      entries.should contain("file1.txt")
      entries.should contain("child")
    end
  end

  describe "empty directory" do
    it "iterates empty directory" do
      vfs = VFS.memory
      vfs.dir.mkdir("/empty")

      dir = vfs.dir.open("/empty")
      children = dir.children
      dir.close

      children.should be_empty
    end

    it "returns nil when reading empty directory" do
      vfs = VFS.memory
      vfs.dir.mkdir("/emptyread")

      dir = vfs.dir.open("/emptyread")
      # Read past . and ..
      dir.read # .
      dir.read # ..
      dir.read.should be_nil
      dir.close
    end

    it "raises IO::Error when operating on a closed VirtualDir" do
      vfs = VFS.memory
      vfs.dir.mkdir("/closed_ops")
      dir = vfs.dir.open("/closed_ops")
      dir.close

      expect_raises(IO::Error, /Closed/) { dir.read }
      expect_raises(IO::Error, /Closed/) { dir.entries }
      expect_raises(IO::Error, /Closed/) { dir.rewind }
      expect_raises(IO::Error, /Closed/) { dir.pos = 0 }
    end
  end
end
