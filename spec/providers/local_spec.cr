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
end
