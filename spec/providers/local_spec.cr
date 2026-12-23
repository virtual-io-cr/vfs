require "../spec_helper"

describe VFS::LocalProvider do
  describe "symlink edge cases" do
    it "handles broken symlinks" do
      tempdir = Dir.tempdir
      test_path = Path.new(tempdir, "vfs_test_broken_symlink_#{Time.utc.to_unix_ms}")
      Dir.mkdir_p(test_path)

      begin
        provider = VFS::LocalProvider.new
        target_file = Path.new(test_path, "nonexistent.txt")
        link_file = Path.new(test_path, "broken_link.txt")

        # Create symlink to non-existent file
        provider.symlink(target_file.to_s, link_file.to_s)

        # Link exists but target doesn't
        provider.symlink?(link_file.to_s).should be_true

        # Getting info without following symlinks should work
        info = provider.info(link_file.to_s, follow_symlinks: false)
        info.type.symlink?.should be_true
      ensure
        FileUtils.rm_rf(test_path)
      end
    end
  end

  describe "root-jail sandboxing" do
    it "confines reads, writes, directories, and tempfiles inside root" do
      base = Path.new(Dir.tempdir, "vfs_jail_#{Random::Secure.hex(6)}")
      jail = base / "jail"
      Dir.mkdir_p(jail)

      begin
        vfs = VFS.local(root: jail.to_s)
        vfs.dir.mkdir("/sub")
        vfs.file.write("/sub/hello.txt", "sandboxed")
        vfs.file.read("/sub/hello.txt").should eq("sandboxed")
        ::File.read(jail / "sub" / "hello.txt").should eq("sandboxed")

        vfs.dir.children("/").should contain("sub")

        tmp = vfs.file.tempfile("prefix_", ".tmp")
        tmp.print("temp")
        tmp.close
        ::File.realpath(tmp.path).starts_with?(::File.realpath(jail.to_s)).should be_true
      ensure
        FileUtils.rm_rf(base)
      end
    end

    it "blocks path traversal attempts with File::AccessDeniedError" do
      base = Path.new(Dir.tempdir, "vfs_jail_trav_#{Random::Secure.hex(6)}")
      jail = base / "jail"
      secret = base / "secret.txt"
      Dir.mkdir_p(jail)
      ::File.write(secret, "top-secret")

      begin
        provider = VFS::LocalProvider.new(root: jail.to_s)

        ["/../secret.txt", "../../secret.txt", "/sub/../../secret.txt"].each do |bad_path|
          expect_raises(File::AccessDeniedError) do
            provider.open(bad_path, "r")
          end
          expect_raises(File::AccessDeniedError) do
            provider.info(bad_path)
          end
          expect_raises(File::AccessDeniedError) do
            provider.info?(bad_path)
          end
        end
      ensure
        FileUtils.rm_rf(base)
      end
    end

    it "rejects null bytes in paths with ArgumentError" do
      base = Path.new(Dir.tempdir, "vfs_jail_null_#{Random::Secure.hex(6)}")
      Dir.mkdir_p(base)

      begin
        vfs = VFS.local(root: base.to_s)
        expect_raises(ArgumentError) do
          vfs.file.read("/bad\0path.txt")
        end
        expect_raises(ArgumentError) do
          vfs.provider.open("/bad\0path.txt", "r")
        end
      ensure
        FileUtils.rm_rf(base)
      end
    end

    it "blocks symlink escapes (existing, broken, and creation)" do
      base = Path.new(Dir.tempdir, "vfs_jail_sym_#{Random::Secure.hex(6)}")
      jail = base / "jail"
      outside = base / "outside.txt"
      Dir.mkdir_p(jail)
      ::File.write(outside, "outside-secret")
      # Pre-create an escape symlink inside jail pointing outside
      ::File.symlink(outside.to_s, (jail / "escape_link").to_s)
      # Pre-create a broken symlink pointing outside
      ::File.symlink((base / "nonexistent_outside.txt").to_s, (jail / "broken_escape").to_s)

      begin
        provider = VFS::LocalProvider.new(root: jail.to_s)

        expect_raises(File::AccessDeniedError) do
          provider.read("/escape_link")
        end
        expect_raises(File::AccessDeniedError) do
          provider.info("/escape_link", follow_symlinks: true)
        end
        expect_raises(File::AccessDeniedError) do
          provider.open("/broken_escape", "w")
        end
        expect_raises(File::AccessDeniedError) do
          provider.link("/escape_link", "/hardlink_escape")
        end
        expect_raises(File::AccessDeniedError) do
          provider.symlink("/etc/passwd", "/bad_abs_link")
        end
        expect_raises(File::AccessDeniedError) do
          provider.symlink("../../outside.txt", "/bad_rel_link")
        end
        expect_raises(File::AccessDeniedError) do
          provider.rename("/escape_link", "/../moved")
        end
      ensure
        FileUtils.rm_rf(base)
      end
    end
  end

  describe "pipe" do
    it "creates a working pipe of VirtualFiles" do
      provider = VFS::LocalProvider.new
      reader, writer = provider.pipe
      begin
        writer.print("hello pipe")
        writer.close
        reader.gets_to_end.should eq("hello pipe")
      ensure
        reader.close unless reader.closed?
        writer.close unless writer.closed?
      end
    end
  end
end
