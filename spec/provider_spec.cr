require "./spec_helper"

# Shared examples for testing provider implementations
module ProviderSpecs
  def self.test_provider(provider_name : String, &block : -> VFS::Provider)
    describe provider_name do
      describe "file operations" do
        it "writes and reads files" do
          provider = block.call
          next if provider.readonly?
          provider.write("/test.txt", "hello world")
          provider.read("/test.txt").should eq("hello world")
        end

        it "opens files for reading" do
          provider = block.call
          next if provider.readonly?
          provider.write("/test.txt", "content")
          io = provider.open("/test.txt", "r")
          io.gets_to_end.should eq("content")
          io.close
        end

        it "opens files for writing" do
          provider = block.call
          next if provider.readonly?
          io = provider.open("/test.txt", "w")
          io << "new content"
          io.close
          provider.read("/test.txt").should eq("new content")
        end

        it "opens files for appending" do
          provider = block.call
          next if provider.readonly?
          provider.write("/test.txt", "first")
          io = provider.open("/test.txt", "a")
          io << " second"
          io.close
          provider.read("/test.txt").should eq("first second")
        end

        it "checks file existence" do
          provider = block.call
          next if provider.readonly?
          provider.exists?("/missing.txt").should be_false
          provider.write("/exists.txt", "")
          provider.exists?("/exists.txt").should be_true
        end

        it "checks if path is a file" do
          provider = block.call
          next if provider.readonly?
          provider.write("/file.txt", "")
          provider.mkdir("/dir", File::Permissions.new(0o755))
          provider.file?("/file.txt").should be_true
          provider.file?("/dir").should be_false
        end

        it "deletes files" do
          provider = block.call
          next if provider.readonly?
          provider.write("/delete_me.txt", "")
          provider.exists?("/delete_me.txt").should be_true
          provider.delete_file("/delete_me.txt")
          provider.exists?("/delete_me.txt").should be_false
        end

        it "renames files" do
          provider = block.call
          next if provider.readonly?
          provider.write("/old.txt", "content")
          provider.rename("/old.txt", "/new.txt")
          provider.exists?("/old.txt").should be_false
          provider.exists?("/new.txt").should be_true
          provider.read("/new.txt").should eq("content")
        end

        it "copies files" do
          provider = block.call
          next if provider.readonly?
          provider.write("/source.txt", "content")
          provider.copy("/source.txt", "/dest.txt")
          provider.read("/source.txt").should eq("content")
          provider.read("/dest.txt").should eq("content")
        end

        it "gets file size" do
          provider = block.call
          next if provider.readonly?
          provider.write("/sized.txt", "12345")
          provider.size("/sized.txt").should eq(5)
        end

        it "checks if file is empty" do
          provider = block.call
          next if provider.readonly?
          provider.write("/empty.txt", "")
          provider.write("/full.txt", "content")
          provider.empty?("/empty.txt").should be_true
          provider.empty?("/full.txt").should be_false
        end

        it "gets file info" do
          provider = block.call
          next if provider.readonly?
          provider.write("/info.txt", "test")
          info = provider.info("/info.txt")
          info.type.file?.should be_true
          info.size.should eq(4)
        end

        it "gets file info or nil" do
          provider = block.call
          next if provider.readonly?
          provider.info?("/missing.txt").should be_nil
          provider.write("/exists.txt", "")
          provider.info?("/exists.txt").should_not be_nil
        end

        it "reads lines from file" do
          provider = block.call
          next if provider.readonly?
          provider.write("/lines.txt", "line1\nline2\nline3")
          lines = provider.read_lines("/lines.txt")
          lines.should eq(["line1", "line2", "line3"])
        end

        it "iterates over lines" do
          provider = block.call
          next if provider.readonly?
          provider.write("/lines.txt", "a\nb\nc")
          result = [] of String
          provider.each_line("/lines.txt") { |line| result << line }
          result.should eq(["a", "b", "c"])
        end

        it "touches files" do
          provider = block.call
          next if provider.readonly?
          # Use unique filename to avoid conflicts with leftover S3 data
          touch_file = "/touched_#{Time.utc.to_unix_ms}.txt"
          provider.exists?(touch_file).should be_false
          provider.touch(touch_file)
          provider.exists?(touch_file).should be_true
          provider.read(touch_file).should eq("")
        end

        it "updates file times with utime" do
          provider = block.call
          next if provider.readonly?
          next unless provider.supports_utime?
          provider.write("/timed.txt", "")
          time = Time.utc(2020, 1, 1)
          provider.utime("/timed.txt", time, time)
          info = provider.info("/timed.txt")
          info.modification_time.should eq(time)
        end

        it "changes file permissions" do
          provider = block.call
          next if provider.readonly?
          next unless provider.supports_chmod?
          provider.write("/perms.txt", "")
          provider.chmod("/perms.txt", File::Permissions.new(0o644))
          info = provider.info("/perms.txt")
          info.permissions.should eq(File::Permissions.new(0o644))
        end
      end

      describe "error handling" do
        it "raises error when reading non-existent file" do
          provider = block.call
          expect_raises(File::NotFoundError) do
            provider.read("/nonexistent.txt")
          end
        end

        it "raises error when opening non-existent file for reading" do
          provider = block.call
          expect_raises(File::NotFoundError) do
            provider.open("/nonexistent.txt", "r")
          end
        end

        it "raises error when deleting non-existent file" do
          provider = block.call
          # Readonly providers may raise ReadOnlyError before checking existence
          next if provider.readonly?
          # S3 delete is idempotent - doesn't raise error
          next unless provider.delete_raises_on_missing?
          expect_raises(File::NotFoundError) do
            provider.delete_file("/nonexistent.txt")
          end
        end

        it "raises error when renaming non-existent file" do
          provider = block.call
          # Readonly providers may raise ReadOnlyError before checking existence
          next if provider.readonly?
          # S3 may raise File::Error instead of File::NotFoundError
          next unless provider.delete_raises_on_missing?
          expect_raises(File::NotFoundError) do
            provider.rename("/nonexistent.txt", "/new.txt")
          end
        end

        it "raises error when getting info of non-existent file" do
          provider = block.call
          expect_raises(File::NotFoundError) do
            provider.info("/nonexistent.txt")
          end
        end

        it "raises error when creating directory that already exists" do
          provider = block.call
          # Need to be able to create dir to test this
          next if provider.readonly?
          # S3 mkdir is idempotent (PUT is idempotent)
          next unless provider.mkdir_raises_on_exists?
          provider.mkdir("/dup", File::Permissions.new(0o755))
          expect_raises(File::AlreadyExistsError) do
            provider.mkdir("/dup", File::Permissions.new(0o755))
          end
        end

        it "raises error when removing non-empty directory" do
          provider = block.call
          # Need to be able to create dir to test this
          next if provider.readonly?
          provider.mkdir("/nonempty", File::Permissions.new(0o755))
          provider.write("/nonempty/file.txt", "content")
          expect_raises(IO::Error) do
            provider.rmdir("/nonempty")
          end
        end
      end

      describe "directory operations" do
        it "creates directories" do
          provider = block.call
          next if provider.readonly?
          provider.mkdir("/testdir", File::Permissions.new(0o755))
          provider.directory?("/testdir").should be_true
        end

        it "creates nested directories with mkdir_p" do
          provider = block.call
          next if provider.readonly?
          provider.mkdir_p("/a/b/c", File::Permissions.new(0o755))
          provider.directory?("/a").should be_true
          provider.directory?("/a/b").should be_true
          provider.directory?("/a/b/c").should be_true
        end

        it "removes directories" do
          provider = block.call
          next if provider.readonly?
          provider.mkdir("/removeme", File::Permissions.new(0o755))
          provider.directory?("/removeme").should be_true
          provider.rmdir("/removeme")
          provider.directory?("/removeme").should be_false
        end

        it "lists directory entries" do
          provider = block.call
          next if provider.readonly?
          provider.mkdir("/listdir", File::Permissions.new(0o755))
          provider.write("/listdir/file1.txt", "")
          provider.write("/listdir/file2.txt", "")
          entries = provider.entries("/listdir")
          entries.should contain(".")
          entries.should contain("..")
          entries.should contain("file1.txt")
          entries.should contain("file2.txt")
        end

        it "lists directory children without . and .." do
          provider = block.call
          next if provider.readonly?
          provider.mkdir("/childdir", File::Permissions.new(0o755))
          provider.write("/childdir/file.txt", "")
          children = provider.children("/childdir")
          children.should_not contain(".")
          children.should_not contain("..")
          children.should contain("file.txt")
        end

        it "checks if directory is empty" do
          provider = block.call
          next if provider.readonly?
          provider.mkdir("/emptydir", File::Permissions.new(0o755))
          provider.mkdir("/fulldir", File::Permissions.new(0o755))
          provider.write("/fulldir/file.txt", "")
          provider.empty?("/emptydir").should be_true
          provider.empty?("/fulldir").should be_false
        end

        it "provides temp directory" do
          provider = block.call
          next unless provider.supports_temp_directory?
          temp = provider.temp_directory
          temp.should_not be_empty
        end
      end

      describe "file modes" do
        it "handles r+ mode (read and write existing file)" do
          provider = block.call
          next if provider.readonly?
          provider.write("/rplus.txt", "initial")
          io = provider.open("/rplus.txt", "r+")
          content = io.gets_to_end
          content.should eq("initial")
          io.close
        end

        it "handles w+ mode (truncate and read/write)" do
          provider = block.call
          next if provider.readonly?
          provider.write("/wplus.txt", "old")
          io = provider.open("/wplus.txt", "w+")
          io << "new"
          io.close
          provider.read("/wplus.txt").should eq("new")
        end

        it "handles a+ mode (append and read)" do
          provider = block.call
          next if provider.readonly?
          provider.write("/aplus.txt", "start")
          io = provider.open("/aplus.txt", "a+")
          io << " end"
          io.close
          provider.read("/aplus.txt").should eq("start end")
        end

        it "creates a file exclusively with x modes" do
          provider = block.call
          next if provider.readonly?
          unless provider.supports_exclusive_create?
            expect_raises(ArgumentError) { provider.open("/exclusive.txt", "x") }
            next
          end
          {"x", "xb", "x+", "x+b", "xb+"}.each_with_index do |mode, index|
            path = "/exclusive#{index}.txt"
            io = provider.open(path, mode)
            # The name is taken before anything is written.
            expect_raises(File::AlreadyExistsError) { provider.open(path, mode) }
            io << "mine"
            io.close
            expect_raises(File::AlreadyExistsError) { provider.open(path, mode) }
            provider.read(path).should eq("mine")
          end
          provider.mkdir("/exclusive_dir", File::Permissions.new(0o755))
          expect_raises(File::AlreadyExistsError) { provider.open("/exclusive_dir", "x") }
        end

        it "does not follow a symlink in exclusive mode" do
          provider = block.call
          next if provider.readonly? || !provider.supports_symlinks?
          provider.symlink("/missing.txt", "/dangling.txt")
          expect_raises(File::AlreadyExistsError) { provider.open("/dangling.txt", "x") }
          provider.exists?("/missing.txt").should be_false
        end

        it "rejects unknown modes" do
          provider = block.call
          next if provider.readonly?
          {"", "z", "rx", "wbb", "w++"}.each do |mode|
            expect_raises(Exception, /mode/) { provider.open("/mode.txt", mode) }
          end
        end

        it "handles binary data with read mode" do
          provider = block.call
          next if provider.readonly?
          provider.write("/binary.dat", "\x00\x01\x02")
          io = provider.open("/binary.dat", "r")
          bytes = Bytes.new(3)
          io.read(bytes)
          bytes.should eq(Bytes[0, 1, 2])
          io.close
        end

        it "handles binary data with write mode" do
          provider = block.call
          next if provider.readonly?
          io = provider.open("/binary.dat", "w")
          io.write(Bytes[0xFF, 0xFE, 0xFD])
          io.close
          content = provider.read("/binary.dat")
          content.bytes.to_a.should eq([0xFF, 0xFE, 0xFD])
        end
      end

      describe "permission checks" do
        it "checks if file is readable" do
          provider = block.call
          next if provider.readonly?
          provider.write("/read.txt", "content")
          provider.readable?("/read.txt").should be_true
        end

        it "checks if file is writable" do
          provider = block.call
          next if provider.readonly?
          provider.write("/write.txt", "content")
          provider.writable?("/write.txt").should be_true
        end

        it "checks if file is executable" do
          provider = block.call
          next if provider.readonly?
          next unless provider.supports_chmod?
          provider.write("/exec.txt", "content")
          provider.chmod("/exec.txt", File::Permissions.new(0o755))
          provider.executable?("/exec.txt").should be_true
        end

        it "returns false for non-existent files" do
          provider = block.call
          provider.readable?("/missing.txt").should be_false
          provider.writable?("/missing.txt").should be_false
          provider.executable?("/missing.txt").should be_false
        end
      end

      describe "file comparison" do
        it "compares files with same?" do
          provider = block.call
          next if provider.readonly?
          provider.write("/file1.txt", "content")
          # Same file should return true
          provider.same?("/file1.txt", "/file1.txt").should be_true
        end

        it "compares different files with same?" do
          provider = block.call
          next if provider.readonly?
          provider.write("/file1.txt", "content1")
          provider.write("/file2.txt", "content2")
          provider.same?("/file1.txt", "/file2.txt").should be_false
        end

        it "compares file contents with same_content?" do
          provider = block.call
          next if provider.readonly?
          provider.write("/a.txt", "same")
          provider.write("/b.txt", "same")
          provider.write("/c.txt", "different")
          provider.same_content?("/a.txt", "/b.txt").should be_true
          provider.same_content?("/a.txt", "/c.txt").should be_false
        end
      end

      describe "temporary files" do
        it "generates unique tempnames" do
          provider = block.call
          next unless provider.supports_temp_directory?
          names = Array.new(3) { provider.tempname("test", ".tmp") }
          names.uniq.size.should eq(3)
        end

        it "creates tempfile" do
          provider = block.call
          next if provider.readonly?
          next unless provider.supports_temp_directory?
          io = provider.tempfile("test", ".tmp")
          io.should be_a(IO)
          io.close
        end
      end

      describe "path resolution" do
        it "resolves real_path" do
          provider = block.call
          next if provider.readonly?
          provider.write("/real.txt", "content")
          provider.real_path("/real.txt").should eq("/real.txt")
        end
      end

      describe "edge cases" do
        it "handles empty file paths correctly" do
          provider = block.call
          next if provider.readonly?
          provider.write("/empty_name.txt", "")
          provider.exists?("/empty_name.txt").should be_true
          provider.read("/empty_name.txt").should eq("")
        end

        it "handles paths with multiple slashes" do
          provider = block.call
          next if provider.readonly?
          provider.mkdir("/test", File::Permissions.new(0o755))
          provider.write("/test/file.txt", "content")
          provider.read("//test//file.txt").should eq("content")
        end

        it "handles paths with . and .." do
          provider = block.call
          next if provider.readonly?
          provider.mkdir("/dir1", File::Permissions.new(0o755))
          provider.mkdir("/dir2", File::Permissions.new(0o755))
          provider.write("/dir1/file.txt", "test")
          provider.read("/dir2/../dir1/./file.txt").should eq("test")
        end

        it "handles large files" do
          provider = block.call
          next if provider.readonly?
          large_content = "x" * (1024 * 1024) # 1MB
          provider.write("/large.txt", large_content)
          provider.size("/large.txt").should eq(1024 * 1024)
          provider.read("/large.txt").should eq(large_content)
        end

        it "handles files with special characters in names" do
          provider = block.call
          next if provider.readonly?
          provider.write("/file-with_special.chars.txt", "content")
          provider.exists?("/file-with_special.chars.txt").should be_true
          provider.read("/file-with_special.chars.txt").should eq("content")
        end

        it "handles unicode filenames" do
          provider = block.call
          next if provider.readonly?
          provider.write("/файл.txt", "unicode")
          provider.exists?("/файл.txt").should be_true
          provider.read("/файл.txt").should eq("unicode")
        end
      end

      describe "safe methods" do
        it "delete? returns false for non-existent files" do
          provider = block.call
          # S3 delete is idempotent - always returns true even for non-existent files
          next unless provider.delete_raises_on_missing?
          provider.delete?("/nonexistent.txt").should be_false
        end

        it "delete? returns true and deletes when file exists" do
          provider = block.call
          next if provider.readonly?
          provider.write("/test.txt", "content")
          provider.delete?("/test.txt").should be_true
          provider.exists?("/test.txt").should be_false
        end

        it "readlink? returns nil for non-existent files" do
          provider = block.call
          provider.readlink?("/nonexistent_link").should be_nil
        end

        it "readlink? returns nil for regular files" do
          provider = block.call
          next if provider.readonly?
          provider.write("/regular.txt", "content")
          provider.readlink?("/regular.txt").should be_nil
        end
      end

      describe "symlink operations" do
        it "creates and reads symlinks" do
          provider = block.call
          next unless provider.supports_symlinks?
          next if provider.readonly?

          provider.write("/target.txt", "content")
          provider.symlink("/target.txt", "/link.txt")
          provider.symlink?("/link.txt").should be_true
          provider.readlink("/link.txt").should eq("/target.txt")
        end

        it "follows symlinks when reading" do
          provider = block.call
          next unless provider.supports_symlinks?
          next if provider.readonly?

          provider.write("/target.txt", "hello")
          provider.symlink("/target.txt", "/link.txt")
          provider.read("/link.txt").should eq("hello")
        end

        it "readlink? returns target for symlinks" do
          provider = block.call
          next unless provider.supports_symlinks?
          next if provider.readonly?

          provider.write("/target.txt", "content")
          provider.symlink("/target.txt", "/link.txt")
          result = provider.readlink?("/link.txt")
          result.should eq("/target.txt")
        end

        it "info with follow_symlinks: false returns symlink info" do
          provider = block.call
          next unless provider.supports_symlinks?
          next if provider.readonly?

          provider.write("/target.txt", "content")
          provider.symlink("/target.txt", "/link.txt")
          info = provider.info("/link.txt", follow_symlinks: false)
          info.type.symlink?.should be_true
        end

        it "raises NotImplementedError when symlinks not supported" do
          provider = block.call
          next if provider.supports_symlinks?

          expect_raises(NotImplementedError) do
            provider.symlink("/a", "/b")
          end
        end
      end

      describe "hard link operations" do
        it "creates hard links" do
          provider = block.call
          next unless provider.supports_hard_links?
          next if provider.readonly?

          provider.write("/file1.txt", "content")
          provider.link("/file1.txt", "/file2.txt")
          provider.exists?("/file1.txt").should be_true
          provider.exists?("/file2.txt").should be_true
        end

        it "hard links share same content" do
          provider = block.call
          next unless provider.supports_hard_links?
          next if provider.readonly?

          provider.write("/file1.txt", "original")
          provider.link("/file1.txt", "/file2.txt")
          provider.read("/file2.txt").should eq("original")
        end

        it "raises NotImplementedError when hard links not supported" do
          provider = block.call
          next if provider.supports_hard_links?

          expect_raises(NotImplementedError) do
            provider.link("/a", "/b")
          end
        end
      end

      describe "file locking" do
        it "acquires exclusive lock" do
          provider = block.call
          next unless provider.supports_locking?
          next if provider.readonly?

          provider.write("/locktest.txt", "content")
          handle = provider.open("/locktest.txt", "r")
          provider.flock_exclusive("/locktest.txt", handle, blocking: true)
          provider.flock_unlock("/locktest.txt", handle)
          handle.close
        end

        it "acquires shared lock" do
          provider = block.call
          next unless provider.supports_locking?
          next if provider.readonly?

          provider.write("/locktest.txt", "content")
          handle = provider.open("/locktest.txt", "r")
          provider.flock_shared("/locktest.txt", handle, blocking: true)
          provider.flock_unlock("/locktest.txt", handle)
          handle.close
        end

        it "allows multiple shared locks" do
          provider = block.call
          next unless provider.supports_locking?
          next if provider.readonly?

          provider.write("/locktest.txt", "content")
          handle1 = provider.open("/locktest.txt", "r")
          handle2 = provider.open("/locktest.txt", "r")

          provider.flock_shared("/locktest.txt", handle1, blocking: true)
          provider.flock_shared("/locktest.txt", handle2, blocking: true)

          provider.flock_unlock("/locktest.txt", handle1)
          provider.flock_unlock("/locktest.txt", handle2)
          handle1.close
          handle2.close
        end

        it "raises NotImplementedError when locking not supported" do
          provider = block.call
          next if provider.supports_locking?

          expect_raises(NotImplementedError) do
            provider.flock_exclusive("/test.txt", IO::Memory.new)
          end
        end
      end

      describe "sync operations" do
        it "flushes file data with fsync" do
          provider = block.call
          next unless provider.supports_fsync?
          next if provider.readonly?

          provider.write("/synctest.txt", "data")
          handle = provider.open("/synctest.txt", "r+")
          provider.fsync("/synctest.txt", handle, flush_metadata: true)
          handle.close
        end

        it "raises NotImplementedError when fsync not supported" do
          provider = block.call
          next if provider.supports_fsync?

          expect_raises(NotImplementedError) do
            provider.fsync("/test.txt", IO::Memory.new)
          end
        end
      end

      describe "error handling" do
        it "raises ReadOnlyError for writes when readonly" do
          provider = block.call
          next unless provider.readonly?

          expect_raises(VFS::ReadOnlyError) do
            provider.write("/test.txt", "content")
          end
        end

        it "raises ReadOnlyError for delete when readonly" do
          provider = block.call
          next unless provider.readonly?

          expect_raises(VFS::ReadOnlyError) do
            provider.delete_file("/test.txt")
          end
        end

        it "raises ReadOnlyError for mkdir when readonly" do
          provider = block.call
          next unless provider.readonly?

          expect_raises(VFS::ReadOnlyError) do
            provider.mkdir("/test", File::Permissions.new(0o755))
          end
        end
      end
    end
  end
end

# Wrapper for LocalProvider that prefixes all paths (for isolated testing)
class LocalProviderWrapper < VFS::Provider
  def initialize(@provider : VFS::LocalProvider, @prefix : String)
  end

  private def prefixed(path : Path | String) : String
    Path.new(@prefix, path.to_s.lstrip('/')).to_s
  end

  # Remove prefix from a path returned by the provider
  private def unprefixed(path : String) : String
    if path.starts_with?(@prefix)
      result = path[@prefix.size..]
      result.starts_with?("/") ? result : "/#{result}"
    else
      path
    end
  end

  def open(path : Path | String, mode : String) : IO
    @provider.open(prefixed(path), mode)
  end

  def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
    @provider.info(prefixed(path), follow_symlinks)
  end

  def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
    @provider.info?(prefixed(path), follow_symlinks)
  end

  def delete_file(path : Path | String) : Nil
    @provider.delete_file(prefixed(path))
  end

  def rename(old_path : Path | String, new_path : Path | String) : Nil
    @provider.rename(prefixed(old_path), prefixed(new_path))
  end

  def chmod(path : Path | String, permissions : File::Permissions) : Nil
    @provider.chmod(prefixed(path), permissions)
  end

  def chown(path : Path | String, uid : Int, gid : Int) : Nil
    @provider.chown(prefixed(path), uid, gid)
  end

  def utime(path : Path | String, atime : Time, mtime : Time) : Nil
    @provider.utime(prefixed(path), atime, mtime)
  end

  def link(old_path : Path | String, new_path : Path | String) : Nil
    @provider.link(prefixed(old_path), prefixed(new_path))
  end

  def symlink(old_path : Path | String, new_path : Path | String) : Nil
    # Create symlink with prefixed target to prefixed link location
    @provider.symlink(prefixed(old_path), prefixed(new_path))
  end

  def readlink(path : Path | String) : String
    # Return unprefixed path so tests see virtual path
    result = @provider.readlink(prefixed(path))
    unprefixed(result)
  end

  def mkdir(path : Path | String, mode : File::Permissions) : Nil
    @provider.mkdir(prefixed(path), mode)
  end

  def rmdir(path : Path | String) : Nil
    @provider.rmdir(prefixed(path))
  end

  def entries(path : Path | String) : Array(String)
    @provider.entries(prefixed(path))
  end

  def temp_directory : String
    "/tmp"
  end

  # Forward capability methods to wrapped provider
  def readonly? : Bool
    @provider.readonly?
  end

  def supports_symlinks? : Bool
    @provider.supports_symlinks?
  end

  def supports_hard_links? : Bool
    @provider.supports_hard_links?
  end

  def supports_chmod? : Bool
    @provider.supports_chmod?
  end

  def supports_chown? : Bool
    @provider.supports_chown?
  end

  def supports_exclusive_create? : Bool
    @provider.supports_exclusive_create?
  end

  def supports_locking? : Bool
    @provider.supports_locking?
  end

  def supports_fsync? : Bool
    @provider.supports_fsync?
  end

  def supports_temp_directory? : Bool
    @provider.supports_temp_directory?
  end

  # Forward locking methods to wrapped provider
  def flock_exclusive(path : Path | String, handle : IO, blocking : Bool = true) : Nil
    @provider.flock_exclusive(prefixed(path), handle, blocking)
  end

  def flock_shared(path : Path | String, handle : IO, blocking : Bool = true) : Nil
    @provider.flock_shared(prefixed(path), handle, blocking)
  end

  def flock_unlock(path : Path | String, handle : IO) : Nil
    @provider.flock_unlock(prefixed(path), handle)
  end

  # Forward fsync to wrapped provider
  def fsync(path : Path | String, handle : IO, flush_metadata = true) : Nil
    @provider.fsync(prefixed(path), handle, flush_metadata)
  end
end

# A jail takes absolute link targets as paths of the host, while the shared
# examples use paths of the provider.
class JailedProviderWrapper < LocalProviderWrapper
  def initialize(provider : VFS::LocalProvider, @root : String)
    super(provider, "/")
  end

  def symlink(old_path : Path | String, new_path : Path | String) : Nil
    @provider.symlink(@root + old_path.to_s, new_path)
  end

  def readlink(path : Path | String) : String
    @provider.readlink(path).lchop(@root)
  end

  def temp_directory : String
    @provider.temp_directory
  end
end

# === PROVIDER SETUP HELPERS ===

# Counter for unique test directory names
module TestCounter
  class_property counter : Int32 = 0
end

# Helper to create a ZipProvider with a fresh in-memory ZIP archive
def create_zip_provider(readonly : Bool = false) : VFS::ZipProvider
  io = IO::Memory.new

  # Create a basic ZIP structure with some initial content
  unless readonly
    Compress::Zip::Writer.open(io) do |zip|
      zip.add("test_file.txt", IO::Memory.new("initial content"))
      zip.add_dir("test_dir/")
    end
    io.rewind
  end

  VFS::ZipProvider.new(io, readonly: readonly)
end

# Helper to create an OverlayProvider with memory-based upper/lower
def create_overlay_provider : VFS::OverlayProvider
  # Create lower provider with some initial content
  lower = VFS::MemoryProvider.new
  lower.mkdir("/lower_dir", File::Permissions.new(0o755))
  lower.write("/lower_dir/lower_file.txt", "from lower")

  # Create empty upper provider
  upper = VFS::MemoryProvider.new

  VFS::OverlayProvider.new(upper: upper, lower: lower)
end

# Check if S3 is configured via environment variables
def s3_configured? : Bool
  ENV.has_key?("VFS_S3_TEST_BUCKET") &&
    ENV.has_key?("VFS_S3_ENDPOINT") &&
    ENV.has_key?("AWS_ACCESS_KEY_ID") &&
    ENV.has_key?("AWS_SECRET_ACCESS_KEY")
end

# Helper to create an S3Provider (only if configured)
def create_s3_provider : VFS::S3Provider
  bucket = ENV["VFS_S3_TEST_BUCKET"]
  endpoint = ENV["VFS_S3_ENDPOINT"]
  access_key = ENV["AWS_ACCESS_KEY_ID"]
  secret_key = ENV["AWS_SECRET_ACCESS_KEY"]
  region = ENV.fetch("AWS_REGION", "us-east-1")

  provider = VFS::S3Provider.new(
    bucket: bucket,
    region: region,
    access_key: access_key,
    secret_key: secret_key,
    endpoint: endpoint
  )

  # Enable metadata for permissions/timestamps support
  provider.store_metadata = true
  provider
end

# === PROVIDER REGISTRATIONS ===

# Test both providers with shared test suite
ProviderSpecs.test_provider("MemoryProvider") { VFS::MemoryProvider.new }

# LocalProvider tests require actual filesystem
# These tests create temporary directories
ProviderSpecs.test_provider("LocalProvider") do
  provider = VFS::LocalProvider.new
  # Use actual temp directory for local provider tests
  tempdir = Dir.tempdir
  # Create unique test directory using counter for uniqueness
  TestCounter.counter += 1
  test_path = Path.new(tempdir, "vfs_test_#{Time.utc.to_unix_ms}_#{TestCounter.counter}")
  Dir.mkdir_p(test_path)
  # Create /tmp directory in the test path
  Dir.mkdir_p(Path.new(test_path, "tmp"))

  wrapped = LocalProviderWrapper.new(provider, test_path.to_s)

  # Clean up after tests
  at_exit { FileUtils.rm_rf(test_path) }

  wrapped
end

# LocalProvider confined to a root directory
ProviderSpecs.test_provider("LocalProvider (jailed)") do
  root = File.join(Dir.tempdir, "vfs_jailed_#{Random::Secure.hex(6)}")
  Dir.mkdir(root)
  at_exit { FileUtils.rm_rf(root) }
  JailedProviderWrapper.new(VFS::LocalProvider.new(root), root)
end

# ZipProvider in read-write mode
ProviderSpecs.test_provider("ZipProvider (read-write)") do
  create_zip_provider(readonly: false)
end

# ZipProvider in read-only mode
ProviderSpecs.test_provider("ZipProvider (read-only)") do
  # Create a zip with some initial content
  io = IO::Memory.new
  Compress::Zip::Writer.open(io) do |zip|
    zip.add("existing_file.txt", IO::Memory.new("readonly content"))
    zip.add_dir("existing_dir/")
  end
  io.rewind
  VFS::ZipProvider.new(io, readonly: true)
end

# OverlayProvider (memory-based for testing)
ProviderSpecs.test_provider("OverlayProvider") do
  create_overlay_provider
end

# S3Provider (conditional - only if environment is configured)
if s3_configured?
  ProviderSpecs.test_provider("S3Provider") do
    create_s3_provider
  end
end
