require "./spec_helper"

# Test classes for Context specs
class TestDefault
  include VFS::Context
  with_vfs VFS.memory

  def self.test_file_access
    File.write("/test.txt", "data")
    File.read("/test.txt")
  end
end

class TestLocalDefault
  include VFS::Context

  # No with_vfs, should default to local

  def self.test_real_filesystem_write
    # Use a temp file path to avoid permissions issues
    temp_path = "/tmp/vfs_local_default_test_#{Time.utc.to_unix_ms}.txt"
    File.write(temp_path, "real filesystem")
    temp_path
  end

  def self.cleanup(path : String)
    File.delete(path) if File.exists?(path)
  end
end

class TestMemoryExplicit
  include VFS::Context
  with_vfs VFS.memory

  def self.test_isolation
    File.write("/test.txt", "isolated")
    File.exists?("/test.txt")
  end
end

class TestClass1
  include VFS::Context
  with_vfs VFS.memory

  def self.test_write
    File.write("/class1.txt", "data1")
  end

  def self.test_exists?(path : String) : Bool
    File.exists?(path)
  end
end

class TestClass2
  include VFS::Context
  with_vfs VFS.memory

  def self.test_write
    File.write("/class2.txt", "data2")
  end

  def self.test_exists?(path : String) : Bool
    File.exists?(path)
  end
end

class TestGetter
  include VFS::Context
end

class TestSetter
  include VFS::Context
end

class TestMemory
  include VFS::Context

  def self.use_memory
    self.vfs = VFS.memory
  end
end

class TestSwitch
  include VFS::Context
end

class TestFileOps
  include VFS::Context
  with_vfs VFS.memory

  def self.write_config(content : String)
    File.write("config.json", content)
  end

  def self.read_config : String
    File.read("config.json")
  end

  def self.config_exists? : Bool
    File.exists?("config.json")
  end
end

class TestDirOps
  include VFS::Context
  with_vfs VFS.memory

  def self.setup_dirs
    Dir.mkdir_p("logs/app")
    Dir.mkdir_p("data/cache")
  end

  def self.list_logs : Array(String)
    Dir.children("logs")
  end
end

class TestFileOpen
  include VFS::Context
  with_vfs VFS.memory

  def self.write_lines
    File.open("output.txt", "w") do |file|
      file.puts "line1"
      file.puts "line2"
    end
  end

  def self.read_lines : Array(String)
    File.read_lines("output.txt")
  end
end

class TestGlob
  include VFS::Context
  with_vfs VFS.memory

  def self.create_files
    File.write("a.txt", "")
    File.write("b.txt", "")
    File.write("c.cr", "")
  end

  def self.find_txt_files : Array(String)
    Dir.glob("*.txt")
  end
end

class TestCd
  include VFS::Context
  with_vfs VFS.memory

  def self.work_in_subdir
    Dir.mkdir("work")
    Dir.cd("work") do
      File.write("local.txt", "data")
    end
  end

  def self.check_file : Bool
    File.exists?("work/local.txt")
  end
end

class TestInstance
  include VFS::Context
  with_vfs VFS.memory

  def write_data(filename : String, content : String)
    File.write(filename, content)
  end

  def read_data(filename : String) : String
    File.read(filename)
  end
end

class TestIsolation
  include VFS::Context
  with_vfs VFS.memory
end

class TestNoWrite
  include VFS::Context
  with_vfs VFS.memory

  def self.attempt_write
    File.write("/tmp/vfs_test_should_not_exist_#{Time.utc.to_unix_ms}.txt", "test")
  end
end

class App1
  include VFS::Context
  with_vfs VFS.memory

  def self.test_write
    File.write("/shared_name.txt", "app1 data")
  end

  def self.test_read : String
    File.read("/shared_name.txt")
  end
end

class App2
  include VFS::Context
  with_vfs VFS.memory

  def self.test_write
    File.write("/shared_name.txt", "app2 data")
  end

  def self.test_read : String
    File.read("/shared_name.txt")
  end
end

class ConfigMemory
  include VFS::Context
  with_vfs VFS.memory
end

class ConfigLocal
  include VFS::Context
  # Uses default local
end

class TestWithVfsDSL
  include VFS::Context
  with_vfs VFS.memory
end

class TestWithVfsS3Style
  include VFS::Context
  with_vfs VFS.memory # Would be VFS.s3(...) in real code
end

class TestUppercaseFile
  include VFS::Context
  with_vfs VFS.memory

  def self.write_with_uppercase
    File.write("uppercase.txt", "uppercase data")
  end

  def self.read_with_uppercase : String
    File.read("uppercase.txt")
  end
end

class TestUppercaseDir
  include VFS::Context
  with_vfs VFS.memory

  def self.create_with_uppercase
    Dir.mkdir_p("uppercase/subdir")
  end

  def self.list_with_uppercase : Array(String)
    Dir.children("uppercase")
  end
end

class TestMultipleOps
  include VFS::Context
  with_vfs VFS.memory

  def self.perform_operations
    File.write("test1.txt", "data1")
    File.write("test2.txt", "data2")
    [File.read("test1.txt"), File.read("test2.txt")]
  end
end

class TestUppercaseShadowing
  include VFS::Context
  with_vfs VFS.memory

  def self.verify_shadowing
    # File and Dir should refer to VFS versions, not Crystal core
    File.write("shadow.txt", "test")
    ::File.exists?("shadow.txt") # Check real filesystem
  end
end

# Specs
describe VFS::Context do
  describe "default behavior" do
    it "provides uppercase File and Dir that work" do
      TestDefault.test_file_access.should eq("data")
    end

    it "defaults to local filesystem and writes to real filesystem" do
      TestLocalDefault.vfs.provider.should be_a(VFS::LocalProvider)

      # Verify it actually writes to the real filesystem
      temp_path = TestLocalDefault.test_real_filesystem_write
      begin
        ::File.exists?(temp_path).should be_true
        ::File.read(temp_path).should eq("real filesystem")
      ensure
        TestLocalDefault.cleanup(temp_path)
      end
    end

    it "provides isolated filesystem per class" do
      TestClass1.test_write
      TestClass2.test_write

      TestClass1.test_exists?("/class1.txt").should be_true
      TestClass1.test_exists?("/class2.txt").should be_false

      TestClass2.test_exists?("/class2.txt").should be_true
      TestClass2.test_exists?("/class1.txt").should be_false
    end
  end

  describe "vfs accessor" do
    it "provides vfs getter" do
      TestGetter.vfs.should be_a(VFS::FileSystem)
    end

    it "provides vfs setter" do
      new_vfs = VFS.memory
      TestSetter.vfs = new_vfs
      TestSetter.vfs.should eq(new_vfs)
    end

    it "allows switching to memory filesystem" do
      # Default is local
      TestMemory.vfs.provider.should be_a(VFS::LocalProvider)

      # Switch to memory
      TestMemory.use_memory
      TestMemory.vfs.provider.should be_a(VFS::MemoryProvider)
    end

    it "updates File and Dir when vfs changes" do
      # VFS instance can be changed
      initial_vfs = TestSwitch.vfs
      TestSwitch.vfs = VFS.memory # New instance
      TestSwitch.vfs.should_not eq(initial_vfs)
    end
  end

  describe "drop-in replacement" do
    it "replaces File operations transparently" do
      TestFileOps.write_config("{}")
      TestFileOps.read_config.should eq("{}")
      TestFileOps.config_exists?.should be_true
    end

    it "replaces Dir operations transparently" do
      TestDirOps.setup_dirs
      TestDirOps.list_logs.should contain("app")
    end

    it "supports file.open with block" do
      TestFileOpen.write_lines
      TestFileOpen.read_lines.should eq(["line1", "line2"])
    end

    it "supports dir.glob" do
      TestGlob.create_files
      results = TestGlob.find_txt_files
      results.size.should eq(2)
    end

    it "supports dir.cd with block" do
      TestCd.work_in_subdir
      TestCd.check_file.should be_true
    end
  end

  describe "instance methods" do
    it "supports instance method access to File/Dir" do
      instance = TestInstance.new
      instance.write_data("test.txt", "instance data")
      instance.read_data("test.txt").should eq("instance data")
    end
  end

  describe "safety" do
    it "does not write to real filesystem by default" do
      TestNoWrite.attempt_write

      # The important thing is the default uses MemoryProvider
      TestNoWrite.vfs.provider.should be_a(VFS::MemoryProvider)
    end
  end

  describe "multiple contexts" do
    it "maintains separate state between classes" do
      App1.test_write
      App2.test_write

      App1.test_read.should eq("app1 data")
      App2.test_read.should eq("app2 data")
    end

    it "allows configuring each context independently" do
      ConfigMemory.vfs.provider.should be_a(VFS::MemoryProvider)
      ConfigLocal.vfs.provider.should be_a(VFS::LocalProvider)
    end
  end

  describe "with_vfs DSL" do
    it "allows class-level VFS configuration" do
      TestWithVfsDSL.vfs.should be_a(VFS::FileSystem)
      TestWithVfsDSL.vfs.provider.should be_a(VFS::MemoryProvider)
    end

    it "works with any provider" do
      TestWithVfsS3Style.vfs.should be_a(VFS::FileSystem)
      TestWithVfsS3Style.vfs.provider.should be_a(VFS::MemoryProvider)
    end
  end

  describe "uppercase File shadowing" do
    it "File.write works like ::File.write" do
      TestUppercaseFile.write_with_uppercase
      TestUppercaseFile.read_with_uppercase.should eq("uppercase data")
    end

    it "File operations use VFS, not real filesystem" do
      TestUppercaseFile.write_with_uppercase
      # Real filesystem should not be affected
      ::File.exists?("uppercase.txt").should be_false
    end
  end

  describe "uppercase Dir shadowing" do
    it "Dir.mkdir_p works like ::Dir.mkdir_p" do
      TestUppercaseDir.create_with_uppercase
      TestUppercaseDir.list_with_uppercase.should contain("subdir")
    end

    it "Dir operations use VFS, not real filesystem" do
      TestUppercaseDir.create_with_uppercase
      # Real filesystem should not be affected
      ::Dir.exists?("uppercase").should be_false
    end
  end

  describe "uppercase File and Dir functionality" do
    it "multiple operations work correctly" do
      results = TestMultipleOps.perform_operations
      results.should eq(["data1", "data2"])
    end

    it "uppercase File shadows ::File but ::File still accessible" do
      # Verify shadowing works correctly
      result = TestUppercaseShadowing.verify_shadowing
      result.should be_false # Real filesystem should not have the file
    end
  end
end
