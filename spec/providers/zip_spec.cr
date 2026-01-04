require "../spec_helper"
require "compress/zip"

describe VFS::ZipProvider do
  describe "VFS.zip factory" do
    it "creates zip filesystem from path" do
      zip_path = "/tmp/vfs_test_factory_#{Time.utc.to_unix_ms}.zip"
      ::File.open(zip_path, "w") do |file|
        Compress::Zip::Writer.open(file) do |zip|
          zip.add("test.txt", IO::Memory.new("hello"))
        end
      end

      begin
        vfs = VFS.zip(zip_path, readonly: true)
        vfs.file.read("/test.txt").should eq("hello")
      ensure
        ::File.delete(zip_path) if ::File.exists?(zip_path)
      end
    end

    it "auto-flushes file writes when enabled" do
      zip_path = "/tmp/vfs_test_autoflush_write_#{Time.utc.to_unix_ms}.zip"
      ::File.open(zip_path, "w") do |file|
        Compress::Zip::Writer.open(file) do |zip|
          zip.add("initial.txt", IO::Memory.new("hello"))
        end
      end

      begin
        vfs = VFS.zip(zip_path, auto_flush: true)
        vfs.file.write("/new.txt", "data")

        vfs2 = VFS.zip(zip_path, readonly: true)
        vfs2.file.read("/new.txt").should eq("data")
      ensure
        ::File.delete(zip_path) if ::File.exists?(zip_path)
      end
    end

    it "auto-flushes mutating operations when enabled" do
      zip_path = "/tmp/vfs_test_autoflush_mutations_#{Time.utc.to_unix_ms}.zip"
      ::File.open(zip_path, "w") do |file|
        Compress::Zip::Writer.open(file) do |zip|
          zip.add("initial.txt", IO::Memory.new("hello"))
        end
      end

      begin
        vfs = VFS.zip(zip_path, auto_flush: true)
        vfs.dir.mkdir("/dir")

        vfs2 = VFS.zip(zip_path, readonly: true)
        vfs2.dir.exists?("/dir").should be_true
      ensure
        ::File.delete(zip_path) if ::File.exists?(zip_path)
      end
    end
  end
end
