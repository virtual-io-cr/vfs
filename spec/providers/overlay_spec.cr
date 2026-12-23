require "../spec_helper"

describe VFS::OverlayProvider do
  describe "basic read/write operations" do
    it "reads from upper layer first" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "lower")
      upper.write("/file.txt", "upper")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.read("/file.txt").should eq("upper")
    end

    it "falls back to lower layer" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "lower")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.read("/file.txt").should eq("lower")
    end

    it "writes to upper layer only" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.write("/file.txt", "new content")

      upper.read("/file.txt").should eq("new content")
      lower.exists?("/file.txt").should be_false
    end

    it "raises error when file not found in either layer" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)

      expect_raises(File::NotFoundError) do
        overlay.read("/nonexistent.txt")
      end
    end
  end

  describe "whiteouts" do
    it "hides deleted files from lower layer" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.exists?("/file.txt").should be_true

      overlay.delete_file("/file.txt")
      overlay.exists?("/file.txt").should be_false

      # Lower still has it
      lower.exists?("/file.txt").should be_true
    end

    it "clears whiteout on new write" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "original")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.delete_file("/file.txt")
      overlay.exists?("/file.txt").should be_false

      overlay.write("/file.txt", "new")
      overlay.exists?("/file.txt").should be_true
      overlay.read("/file.txt").should eq("new")
    end

    it "handles delete of file only in upper" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.write("/file.txt", "content")
      overlay.delete_file("/file.txt")

      overlay.exists?("/file.txt").should be_false
      upper.exists?("/file.txt").should be_false
    end

    it "handles delete of file in both layers" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "lower")
      upper.write("/file.txt", "upper")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.delete_file("/file.txt")

      overlay.exists?("/file.txt").should be_false
      upper.exists?("/file.txt").should be_false
      lower.exists?("/file.txt").should be_true # Still in lower
    end
  end

  describe "copy-on-write" do
    it "copies to upper on modification (append)" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "original")

      overlay = VFS::OverlayProvider.new(upper, lower)

      io = overlay.open("/file.txt", "a")
      io << " appended"
      io.close

      overlay.read("/file.txt").should eq("original appended")
      upper.read("/file.txt").should eq("original appended")
      lower.read("/file.txt").should eq("original") # Unchanged
    end

    it "copies to upper on chmod" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.chmod("/file.txt", File::Permissions.new(0o755))

      upper.exists?("/file.txt").should be_true
      upper.info("/file.txt").permissions.should eq(File::Permissions.new(0o755))
    end

    it "copies to upper on r+ mode" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)

      io = overlay.open("/file.txt", "r+")
      io.close

      upper.exists?("/file.txt").should be_true
    end
  end

  describe "directory merging" do
    it "merges entries from both layers" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.mkdir("/dir", File::Permissions.new(0o755))
      lower.write("/dir/lower.txt", "")

      upper.mkdir("/dir", File::Permissions.new(0o755))
      upper.write("/dir/upper.txt", "")

      overlay = VFS::OverlayProvider.new(upper, lower)
      children = overlay.children("/dir")

      children.should contain("lower.txt")
      children.should contain("upper.txt")
    end

    it "excludes whited-out entries from listing" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.mkdir("/dir", File::Permissions.new(0o755))
      lower.write("/dir/file1.txt", "")
      lower.write("/dir/file2.txt", "")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.delete_file("/dir/file1.txt")

      children = overlay.children("/dir")
      children.should_not contain("file1.txt")
      children.should contain("file2.txt")
    end

    it "handles directory that exists only in lower" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.mkdir("/dir", File::Permissions.new(0o755))
      lower.write("/dir/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)

      overlay.directory?("/dir").should be_true
      overlay.children("/dir").should contain("file.txt")
    end
  end

  describe "opaque directories" do
    it "hides all lower content when opaque" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.mkdir("/dir", File::Permissions.new(0o755))
      lower.write("/dir/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.mkdir("/dir", File::Permissions.new(0o755))
      overlay.mark_opaque("/dir")

      overlay.children("/dir").should_not contain("file.txt")
    end

    it "creates opaque directory on rmdir of merged dir" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.mkdir("/dir", File::Permissions.new(0o755))
      lower.write("/dir/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)
      upper.mkdir("/dir", File::Permissions.new(0o755))

      # Cannot rmdir while lower-layer child is still visible
      expect_raises(File::Error, /not empty/i) do
        overlay.rmdir("/dir")
      end

      # After deleting visible child, rmdir succeeds and marks dir opaque
      overlay.delete_file("/dir/file.txt")
      overlay.rmdir("/dir")

      overlay.directory?("/dir").should be_false
      overlay.exists?("/dir/file.txt").should be_false

      # Recreating the directory preserves opaque marker so lower-layer files are not resurrected
      overlay.mkdir("/dir", File::Permissions.new(0o755))
      overlay.directory?("/dir").should be_true
      overlay.exists?("/dir/file.txt").should be_false
      overlay.children("/dir").should be_empty
    end
  end

  describe "rename" do
    it "renames within upper layer" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.write("/old.txt", "content")
      overlay.rename("/old.txt", "/new.txt")

      overlay.exists?("/old.txt").should be_false
      overlay.exists?("/new.txt").should be_true
      overlay.read("/new.txt").should eq("content")
    end

    it "copies from lower on rename" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/old.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.rename("/old.txt", "/new.txt")

      overlay.exists?("/old.txt").should be_false
      overlay.exists?("/new.txt").should be_true
      lower.exists?("/old.txt").should be_true # Still in lower
      upper.exists?("/new.txt").should be_true # Copied to upper
    end

    it "whiteouts old path when renaming from lower" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/old.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.rename("/old.txt", "/new.txt")

      # Old path should be whited out
      overlay.exists?("/old.txt").should be_false

      # Even though it exists in lower
      lower.exists?("/old.txt").should be_true
    end
  end

  describe "info and metadata" do
    it "returns info from upper when available" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "lower")
      upper.write("/file.txt", "upper")

      overlay = VFS::OverlayProvider.new(upper, lower)
      info = overlay.info("/file.txt")

      info.size.should eq(5) # "upper".bytesize
    end

    it "returns info from lower when not in upper" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "lower")

      overlay = VFS::OverlayProvider.new(upper, lower)
      info = overlay.info("/file.txt")

      info.size.should eq(5) # "lower".bytesize
    end

    it "returns nil for whited-out files" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.delete_file("/file.txt")

      overlay.info?("/file.txt").should be_nil
    end
  end

  describe "parent directory creation" do
    it "creates parent directories in upper when writing" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.write("/a/b/c/file.txt", "content")

      upper.directory?("/a").should be_true
      upper.directory?("/a/b").should be_true
      upper.directory?("/a/b/c").should be_true
      overlay.read("/a/b/c/file.txt").should eq("content")
    end
  end

  describe "metadata persistence" do
    it "saves and loads whiteouts" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file.txt", "content")

      overlay = VFS::OverlayProvider.new(upper, lower, metadata_path: "/.vfs_metadata")
      overlay.delete_file("/file.txt")
      overlay.save_metadata

      # Create new overlay - should load whiteouts
      overlay2 = VFS::OverlayProvider.new(upper, lower, metadata_path: "/.vfs_metadata")
      overlay2.exists?("/file.txt").should be_false
    end
  end

  describe "flatten" do
    it "copies all lower content to upper" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file1.txt", "content1")
      lower.write("/file2.txt", "content2")
      lower.mkdir("/dir", File::Permissions.new(0o755))
      lower.write("/dir/file3.txt", "content3")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.flatten

      upper.exists?("/file1.txt").should be_true
      upper.exists?("/file2.txt").should be_true
      upper.exists?("/dir/file3.txt").should be_true
      upper.read("/file1.txt").should eq("content1")
    end

    it "respects whiteouts during flatten" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      lower.write("/file1.txt", "content1")
      lower.write("/file2.txt", "content2")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.delete_file("/file1.txt")
      overlay.flatten

      upper.exists?("/file1.txt").should be_false
      upper.exists?("/file2.txt").should be_true
    end
  end

  describe "error handling" do
    it "raises error when trying to read non-existent file" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)

      expect_raises(File::NotFoundError) do
        overlay.read("/nonexistent.txt")
      end
    end

    it "raises error when directory already exists" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.mkdir("/dir", File::Permissions.new(0o755))

      expect_raises(File::AlreadyExistsError) do
        overlay.mkdir("/dir", File::Permissions.new(0o755))
      end
    end

    it "raises error when trying to delete non-existent file" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new

      overlay = VFS::OverlayProvider.new(upper, lower)

      expect_raises(File::NotFoundError) do
        overlay.delete_file("/nonexistent.txt")
      end
    end
  end

  describe "symlink operations" do
    it "creates symlinks in upper layer" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create target file in lower
      lower.write("/target.txt", "target content")

      # Create symlink in overlay (should go to upper)
      overlay.symlink("/target.txt", "/link.txt")

      # Symlink should exist in upper layer
      upper.symlink?("/link.txt").should be_true

      # Symlink should be readable through overlay
      overlay.symlink?("/link.txt").should be_true
      overlay.readlink("/link.txt").should eq("/target.txt")
    end

    it "reads symlinks from upper layer first" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create symlink in upper
      upper.write("/upper_target.txt", "upper")
      upper.symlink("/upper_target.txt", "/link.txt")

      # Symlink should be readable through overlay
      overlay.readlink("/link.txt").should eq("/upper_target.txt")
    end

    it "reads symlinks from lower layer when not in upper" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create symlink in lower only
      lower.write("/target.txt", "content")
      lower.symlink("/target.txt", "/link.txt")

      # Symlink should be readable through overlay from lower layer
      overlay.symlink?("/link.txt").should be_true
      overlay.readlink("/link.txt").should eq("/target.txt")
    end

    it "follows symlinks when reading files" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create target file and symlink in lower
      lower.write("/target.txt", "content")
      lower.symlink("/target.txt", "/link.txt")

      # Reading through symlink should work
      overlay.read("/link.txt").should eq("content")
    end

    it "handles whiteouts with symlinks" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create symlink in lower
      lower.write("/target.txt", "content")
      lower.symlink("/target.txt", "/link.txt")

      # Delete symlink through overlay (should whiteout)
      overlay.delete_file("/link.txt")

      # Symlink should be hidden
      overlay.exists?("/link.txt").should be_false
      overlay.symlink?("/link.txt").should be_false

      # But still exists in lower
      lower.symlink?("/link.txt").should be_true
    end
  end

  describe "hard link operations" do
    it "creates hard links with copy-on-write" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create file in lower
      lower.write("/original.txt", "content")

      # Create hard link should copy to upper first
      overlay.link("/original.txt", "/hardlink.txt")

      # Both files should exist in upper
      upper.exists?("/original.txt").should be_true
      upper.exists?("/hardlink.txt").should be_true

      # Content should be identical
      upper.read("/original.txt").should eq("content")
      upper.read("/hardlink.txt").should eq("content")
    end

    it "changes ownership with copy-on-write" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create file in lower
      lower.write("/file.txt", "content")

      # chown should copy to upper
      overlay.chown("/file.txt", 1000, 1000)

      # File should now exist in upper
      upper.exists?("/file.txt").should be_true
    end

    it "changes times with copy-on-write" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      # Create file in lower
      lower.write("/file.txt", "content")

      # utime should copy to upper
      time = Time.utc(2024, 1, 1)
      overlay.utime("/file.txt", time, time)

      # File should now exist in upper
      upper.exists?("/file.txt").should be_true
    end
  end

  describe "hardening: symlink loops, root whiteouts, and directory rename" do
    it "detects symlink loops in info? without stack overflow" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      overlay = VFS::OverlayProvider.new(upper, lower)

      overlay.symlink("/b", "/a")
      overlay.symlink("/a", "/b")

      expect_raises(File::Error, /Too many levels/) do
        overlay.info?("/a", follow_symlinks: true)
      end
    end

    it "hides root-level whited-out files in entries('/')" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      lower.write("/root_a.txt", "a")
      lower.write("/root_b.txt", "b")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.delete_file("/root_a.txt")

      children = overlay.children("/")
      children.should_not contain("root_a.txt")
      children.should contain("root_b.txt")
    end

    it "supports renaming merged directories across layers" do
      upper = VFS::MemoryProvider.new
      lower = VFS::MemoryProvider.new
      lower.mkdir_p("/dir/sub")
      lower.write("/dir/lower.txt", "from_lower")
      lower.write("/dir/sub/nested.txt", "nested")

      overlay = VFS::OverlayProvider.new(upper, lower)
      overlay.write("/dir/upper.txt", "from_upper")
      overlay.rename("/dir", "/moved")

      overlay.directory?("/dir").should be_false
      overlay.exists?("/dir/lower.txt").should be_false
      overlay.directory?("/moved").should be_true
      overlay.read("/moved/lower.txt").should eq("from_lower")
      overlay.read("/moved/upper.txt").should eq("from_upper")
      overlay.read("/moved/sub/nested.txt").should eq("nested")
    end
  end
end
