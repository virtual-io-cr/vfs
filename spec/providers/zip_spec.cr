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

  describe "hardening: zip-slip, zip-bomb, deletion, and IO::Memory flush" do
    it "rejects Zip-Slip traversal entries" do
      zip_io = IO::Memory.new
      Compress::Zip::Writer.open(zip_io) do |zip|
        zip.add("../evil.txt", IO::Memory.new("pwned"))
      end
      zip_io.rewind

      expect_raises(File::AccessDeniedError, /traversal/) do
        VFS::ZipProvider.new(zip_io, readonly: true)
      end
    end

    it "enforces max_file_size and max_total_bytes (Zip-Bomb protection)" do
      zip_io = IO::Memory.new
      Compress::Zip::Writer.open(zip_io) do |zip|
        zip.add("big.txt", IO::Memory.new("A" * 1024))
      end
      zip_io.rewind

      expect_raises(IO::Error, /max_file_size/) do
        VFS::ZipProvider.new(zip_io, readonly: true, max_file_size: 512_i64)
      end

      zip_io.rewind
      expect_raises(IO::Error, /max_total_bytes/) do
        VFS::ZipProvider.new(zip_io, readonly: true, max_total_bytes: 512_i64)
      end
    end

    it "does not resurrect deleted files before flush" do
      zip_io = IO::Memory.new
      Compress::Zip::Writer.open(zip_io) do |zip|
        zip.add("secret.txt", IO::Memory.new("classified"))
      end
      zip_io.rewind

      provider = VFS::ZipProvider.new(zip_io, readonly: false)
      provider.delete_file("/secret.txt")

      provider.exists?("/secret.txt").should be_false
      expect_raises(File::NotFoundError) { provider.open("/secret.txt", "r") }
      expect_raises(File::NotFoundError) { provider.delete_file("/secret.txt") }
      expect_raises(File::NotFoundError) { provider.rename("/secret.txt", "/other.txt") }
      expect_raises(File::NotFoundError) { provider.utime("/secret.txt", Time.utc, Time.utc) }
    end

    it "shrinks IO::Memory cleanly on flush and supports seek/tell on WritableIO" do
      zip_io = IO::Memory.new
      Compress::Zip::Writer.open(zip_io) do |zip|
        zip.add("large.txt", IO::Memory.new("X" * 4096))
        zip.add("keep.txt", IO::Memory.new("ok"))
      end
      zip_io.rewind

      provider = VFS::ZipProvider.new(zip_io, readonly: false)
      provider.delete_file("/large.txt")

      io = provider.open("/seek.txt", "w+")
      io.print("hello world")
      io.seek(6)
      io.tell.should eq(6)
      io.print("zip!!")
      io.rewind
      io.gets_to_end.should eq("hello zip!!")
      io.close

      provider.flush
      provider.close

      zip_io.rewind
      reopened = VFS::ZipProvider.new(zip_io, readonly: true)
      reopened.exists?("/large.txt").should be_false
      reopened.read("/keep.txt").should eq("ok")
      reopened.read("/seek.txt").should eq("hello zip!!")
    end
  end
end
