require "./spec_helper"

# Test top-level scope usage of VFS::Context
# This simulates using VFS::Context at the top level of a script or file

module TopLevelTest
  include VFS::Context
  with_vfs VFS.memory

  def self.test_file_operations
    File.write("toplevel.txt", "top level data")
    File.read("toplevel.txt")
  end

  def self.test_dir_operations
    Dir.mkdir("toplevel_dir")
    Dir.exists?("toplevel_dir")
  end

  def self.verify_isolation
    File.write("isolated.txt", "test")
    # Should not affect real filesystem
    ::File.exists?("isolated.txt")
  end
end

describe "VFS::Context in top-level scope" do
  it "works when included in a module" do
    TopLevelTest.test_file_operations.should eq("top level data")
  end

  it "Dir operations work in top-level scope" do
    TopLevelTest.test_dir_operations.should be_true
  end

  it "does not affect real filesystem" do
    TopLevelTest.verify_isolation.should be_false
  end

  it "can switch providers" do
    initial_provider = TopLevelTest.vfs.provider
    initial_provider.should be_a(VFS::MemoryProvider)

    TopLevelTest.vfs = VFS.memory # New instance
    TopLevelTest.vfs.provider.should be_a(VFS::MemoryProvider)
  end
end
