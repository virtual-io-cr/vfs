require "../spec_helper"

private def with_jail(&)
  jail = ::File.join(::File.realpath(Dir.tempdir), "vfs_jail_#{Random::Secure.hex(6)}")
  Dir.mkdir(jail)
  begin
    yield jail, VFS::LocalProvider.new(jail)
  ensure
    FileUtils.rm_rf(jail)
  end
end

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

  describe "links inside a root jail" do
    it "resolves relative and absolute targets, also in the middle of a path" do
      with_jail do |jail, provider|
        provider.mkdir_p("/a/b/c")
        provider.write("/a/b/file", "content")
        provider.symlink("../b/./c/..", "/a/b/up")
        provider.symlink("#{jail}/a", "/absolute2")
        provider.symlink(jail, "/top")
        provider.read("/a/b/up/file").should eq("content")
        provider.read("/absolute2/b/up/../file").should eq("content")
        provider.read("/top/absolute2/b/file").should eq("content")
        provider.children("/top").sort!.should eq(["a", "absolute2", "top"])
        provider.realpath("/top/absolute2/b/up/file").should eq("/a/b/file")
        provider.realpath("/top").should eq("/")
        provider.realpath("/missing/file").should eq("/missing/file")
        provider.same?("/top/a/b/file", "/a/b/up/file", follow_symlinks: true).should be_true
      end
    end

    it "accepts absolute targets that name the root as it was given" do
      with_jail do |jail, _|
        alias_path = "#{jail}.alias"
        ::File.symlink(jail, alias_path)
        begin
          provider = VFS::LocalProvider.new(alias_path)
          provider.write("/file", "content")
          provider.symlink("#{alias_path}/file", "/link")
          provider.read("/link").should eq("content")
          # The original provider only knows the canonical root.
          VFS::LocalProvider.new(jail).read("/link").should eq("content")
        ensure
          ::File.delete(alias_path)
        end
      end
    end

    it "creates the target of a dangling link inside the root" do
      with_jail do |jail, provider|
        provider.symlink("target", "/link")
        provider.info?("/link").should be_nil
        provider.write("/link", "content")
        ::File.read("#{jail}/target").should eq("content")
        provider.symlink?("/link").should be_true
      end
    end

    it "rejects loops, missing parts, and files used as directories" do
      with_jail do |_, provider|
        provider.symlink("two", "/one")
        provider.symlink("one", "/two")
        provider.write("/file", "")
        expect_raises(File::Error, /symbolic links/) { provider.read("/one") }
        expect_raises(File::Error, /symbolic links/) { provider.info("/one/x") }
        expect_raises(File::NotFoundError) { provider.read("/missing/x") }
        expect_raises(File::NotFoundError) { provider.read("/file/x") }
        provider.info?("/file/x").should be_nil
      end
    end

    it "does not let a link climb above the root" do
      with_jail do |jail, provider|
        provider.mkdir("/dir", File::Permissions.new(0o755))
        ::File.symlink("../../#{::File.basename(jail)}/dir", "#{jail}/dir/loop")
        ::File.symlink("/", "#{jail}/slash")
        ::File.symlink("#{jail}/../", "#{jail}/dotted")
        {"/dir/loop", "/slash", "/dotted", "/slash/etc"}.each do |path|
          expect_raises(File::AccessDeniedError) { provider.entries(path) }
          expect_raises(File::AccessDeniedError) { provider.info?(path) }
          expect_raises(File::AccessDeniedError) { provider.readable?(path) }
        end
        provider.delete_file("/slash")
        provider.symlink?("/slash").should be_false
      end
    end

    it "changes attributes of the target" do
      with_jail do |_, provider|
        provider.write("/file", "content")
        provider.symlink("file", "/link")
        provider.chmod("/link", File::Permissions.new(0o600))
        provider.utime("/link", Time.unix(1), Time.unix(2))
        provider.chown("/link", -1, -1)
        info = provider.info("/file")
        info.permissions.value.should eq(0o600)
        info.modification_time.should eq(Time.unix(2))
        info.same_file?(provider.info("/link")).should be_true
        provider.link("/link", "/hard")
        provider.info("/hard").same_file?(info).should be_true
        provider.readable?("/link").should be_true
        provider.writable?("/link").should be_true
        provider.executable?("/link").should be_false
        provider.executable?("/missing").should be_false
      end
    end

    it "walks directories that can be searched but not listed" do
      with_jail do |jail, provider|
        provider.mkdir("/dir", File::Permissions.new(0o755))
        provider.write("/dir/file", "content")
        ::File.chmod("#{jail}/dir", 0o311)
        begin
          provider.read("/dir/file").should eq("content")
        ensure
          ::File.chmod("#{jail}/dir", 0o755)
        end
      end
    end

    it "leaves the root itself alone" do
      with_jail do |jail, provider|
        expect_raises(File::Error) { provider.rmdir("/") }
        expect_raises(File::Error) { provider.delete_file("/") }
        expect_raises(File::Error) { provider.rename("/", "/other") }
        expect_raises(File::Error) { provider.mkdir("/", File::Permissions.new(0o755)) }
        ::Dir.exists?(jail).should be_true
      end
    end

    it "creates private tempfiles that cannot be placed outside" do
      with_jail do |jail, provider|
        file = provider.tempfile("a", "b", dir: "/deep/dir").as(::File)
        file.close
        ::File.dirname(file.path).should eq("#{jail}/deep/dir")
        ::File.info(file.path).permissions.value.should eq(0o600)
        expect_raises(File::AccessDeniedError) { provider.tempfile("../../../evil") }
      end
    end

    it "does not leak descriptors" do
      with_jail do |_, provider|
        provider.mkdir_p("/a/b")
        provider.write("/a/b/file", "")
        provider.symlink("../b/file", "/a/b/link")
        # The lowest free descriptor stays the same.
        lowest = -> { file = ::File.open("/dev/null"); file.fd.tap { file.close } }
        before = lowest.call
        20.times do
          provider.read("/a/b/link")
          provider.info("/a/b/link")
          provider.entries("/a/b")
          provider.info?("/a/missing/x")
          provider.entries("/a/b/file") rescue nil
          provider.open("/a", "w") rescue nil
        end
        lowest.call.should eq(before)
      end
    end
  end

  describe "exclusive creation without a root" do
    it "opens a new file with the usual permissions" do
      with_jail do |directory, _|
        provider = VFS::LocalProvider.new
        file = provider.open("#{directory}/new", "x+").as(::File)
        file.path.should eq("#{directory}/new")
        file.print("content")
        file.rewind
        file.gets_to_end.should eq("content")
        file.close
        ::File.info("#{directory}/new").permissions.value.should eq(0o644)
        expect_raises(File::NotFoundError) { provider.open("#{directory}/missing/new", "x") }
        expect_raises(ArgumentError) { provider.open("#{directory}/a\0b", "x") }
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
