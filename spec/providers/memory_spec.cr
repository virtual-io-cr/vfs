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
end
