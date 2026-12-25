require "./spec_helper"

# What handles of open files must do, whatever else happens to the file.
# The block returns a provider in which "/file" contains "hello".
private def test_open_handles(name : String, &factory : -> VFS::Provider)
  describe "open handles of #{name}" do
    it "see each other's writes" do
      provider = factory.call
      reader = provider.open("/file", "r")
      reader.gets_to_end.should eq("hello")
      first = provider.open("/file", "r+")
      second = provider.open("/file", "r+")

      first.print("HE")
      first.flush
      second.gets_to_end.should eq("HEllo")
      second.print(" world")
      second.flush
      first.gets_to_end.should eq("llo world")
      reader.gets_to_end.should eq(" world")
      reader.rewind
      reader.gets_to_end.should eq("HEllo world")

      {reader, first, second}.each(&.close)
      provider.read("/file").should eq("HEllo world")
    end

    it "append at the current end of the file" do
      provider = factory.call
      first = provider.open("/file", "a")
      second = provider.open("/file", "a")
      first.print("1")
      first.flush
      second.print("2")
      second.flush
      first.print("3")
      {first, second}.each(&.close)
      provider.read("/file").should eq("hello123")
    end

    it "see a file truncated by opening it, without losing their position" do
      provider = factory.call
      reader = provider.open("/file", "r")
      reader.seek(3)
      writer = provider.open("/file", "w")
      provider.info("/file").size.should eq(0)
      reader.gets_to_end.should eq("")
      writer.print("abcdef")
      writer.flush
      reader.gets_to_end.should eq("def")
      {reader, writer}.each(&.close)
    end

    it "fill the gap when writing past the end" do
      provider = factory.call
      first = provider.open("/file", "r+")
      first.seek(4)
      second = VFS::FileSystem.new(provider).file.open("/file", "r+")
      second.truncate(2)
      first.print("x")
      first.close
      second.truncate(6)
      second.close
      provider.read("/file").should eq("he\0\0x\0")
    end

    it "keep a deleted file without bringing it back" do
      provider = factory.call
      handle = provider.open("/file", "r+")
      reader = provider.open("/file", "r")
      provider.delete_file("/file")

      handle.print("HELLO there")
      handle.flush
      provider.exists?("/file").should be_false
      reader.gets_to_end.should eq("HELLO there")
      provider.children("/").should_not contain("file")

      provider.write("/file", "other")
      handle.print("!")
      handle.close
      reader.close
      provider.read("/file").should eq("other")
    end

    it "keep a deleted file opened only for reading" do
      provider = factory.call
      reader = provider.open("/file", "r")
      provider.delete_file("/file")
      provider.write("/file", "other")
      reader.gets_to_end.should eq("hello")
      reader.close
    end

    it "follow a renamed file" do
      provider = factory.call
      reader = provider.open("/file", "r")
      handle = provider.open("/file", "r+")
      provider.rename("/file", "/moved")
      handle.print("J")
      handle.close
      provider.exists?("/file").should be_false
      provider.read("/moved").should eq("Jello")
      reader.gets_to_end.should eq("Jello")
      reader.close
    end

    it "follow a file opened for reading and then renamed and written" do
      provider = factory.call
      reader = provider.open("/file", "r")
      provider.rename("/file", "/moved")
      provider.write("/moved", "HELLO")
      reader.gets_to_end.should eq("HELLO")
      reader.close
    end

    it "keep a file that another one is renamed over" do
      provider = factory.call
      reader = provider.open("/file", "r")
      provider.write("/new", "other")
      handle = provider.open("/new", "r+")
      provider.rename("/new", "/file")
      handle.print("O")
      handle.close
      provider.read("/file").should eq("Other")
      reader.gets_to_end.should eq("hello")
      reader.close
      provider.exists?("/new").should be_false
    end

    it "keep the target of a rename when it is the source that nobody opened" do
      provider = factory.call
      provider.write("/target", "target")
      reader = provider.open("/target", "r")
      provider.rename("/file", "/target")
      reader.gets_to_end.should eq("target")
      reader.close
      provider.read("/target").should eq("hello")
    end

    it "follow files in a renamed directory" do
      provider = factory.call
      provider.mkdir("/dir", File::Permissions.new(0o755))
      provider.rename("/file", "/dir/file")
      handle = provider.open("/dir/file", "r+")
      provider.rename("/dir", "/moved")
      handle.print("J")
      handle.close
      provider.read("/moved/file").should eq("Jello")
      provider.exists?("/dir").should be_false
    end

    it "share the content of hard links and symbolic links" do
      provider = factory.call
      provider.link("/file", "/hard")
      provider.symlink("file", "/soft")
      reader = provider.open("/file", "r")
      io = provider.open("/hard", "r+")
      io.print("J")
      io.close
      io = provider.open("/soft", "a")
      io.print("!")
      io.close
      provider.symlink?("/soft").should be_true
      reader.gets_to_end.should eq("Jello!")
      reader.close
      provider.delete_file("/file")
      provider.read("/hard").should eq("Jello!")
    end

    it "report the attributes of the file they opened" do
      provider = factory.call
      vfs = VFS::FileSystem.new(provider)
      file = vfs.file.open("/file", "r")
      vfs.file.delete("/file")
      vfs.file.write("/file", "something else")
      file.size.should eq(5)
      file.info.file?.should be_true
      file.close
      # The handle can no longer tell, so the path has to do.
      file.size.should eq(14)
    end
  end
end

private def local_provider : VFS::LocalProvider
  root = File.join(Dir.tempdir, "vfs_handles_#{Random::Secure.hex(6)}")
  Dir.mkdir(root)
  at_exit { FileUtils.rm_rf(root) }
  VFS::LocalProvider.new(root)
end

private def with_file(provider : VFS::Provider) : VFS::Provider
  provider.write("/file", "hello")
  provider
end

test_open_handles("MemoryProvider") { with_file(VFS::MemoryProvider.new) }
test_open_handles("LocalProvider") { with_file(local_provider) }
test_open_handles("OverlayProvider with the file above") do
  with_file(VFS::OverlayProvider.new(VFS::MemoryProvider.new, VFS::MemoryProvider.new))
end
test_open_handles("OverlayProvider with the file below") do
  VFS::OverlayProvider.new(VFS::MemoryProvider.new, with_file(VFS::MemoryProvider.new))
end
test_open_handles("OverlayProvider with local layers") do
  VFS::OverlayProvider.new(local_provider, with_file(local_provider))
end
