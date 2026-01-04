require "./spec_helper"

describe VFS::FileInfo do
  describe "convenience methods" do
    it "checks file type with file?" do
      info = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: Time.utc
      )
      info.file?.should be_true
      info.directory?.should be_false
      info.symlink?.should be_false
    end

    it "checks directory type with directory?" do
      info = VFS::FileInfo.new(
        type: File::Type::Directory,
        permissions: File::Permissions.new(0o755),
        size: 0_i64,
        modification_time: Time.utc
      )
      info.file?.should be_false
      info.directory?.should be_true
      info.symlink?.should be_false
    end

    it "checks symlink type with symlink?" do
      info = VFS::FileInfo.new(
        type: File::Type::Symlink,
        permissions: File::Permissions.new(0o777),
        size: 0_i64,
        modification_time: Time.utc
      )
      info.file?.should be_false
      info.directory?.should be_false
      info.symlink?.should be_true
    end
  end

  describe "#same_file?" do
    it "returns true for identical metadata" do
      time = Time.utc
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        owner_id: "1000",
        group_id: "1000"
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        owner_id: "1000",
        group_id: "1000"
      )
      info1.same_file?(info2).should be_true
    end

    it "returns false for different sizes" do
      time = Time.utc
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 200_i64,
        modification_time: time
      )
      info1.same_file?(info2).should be_false
    end

    it "returns false for different types" do
      time = Time.utc
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 0_i64,
        modification_time: time
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::Directory,
        permissions: File::Permissions.new(0o755),
        size: 0_i64,
        modification_time: time
      )
      info1.same_file?(info2).should be_false
    end

    it "returns false for different modification times" do
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: Time.utc(2020, 1, 1)
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: Time.utc(2020, 1, 2)
      )
      info1.same_file?(info2).should be_false
    end

    it "uses inode/device when available" do
      time = Time.utc
      # Same inode/device = same file
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        inode: 12345_u64,
        device: 789_u64
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o755), # Different permissions
        size: 200_i64,                             # Different size
        modification_time: time,
        inode: 12345_u64, # Same inode
        device: 789_u64   # Same device
      )
      info1.same_file?(info2).should be_true
    end

    it "returns false for different inodes" do
      time = Time.utc
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        inode: 12345_u64,
        device: 789_u64
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        inode: 54321_u64, # Different inode
        device: 789_u64
      )
      info1.same_file?(info2).should be_false
    end

    it "uses path comparison when both have paths" do
      time = Time.utc
      # Same path = same file (even with different metadata)
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        path: "/test/file.txt"
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o755), # Different permissions
        size: 200_i64,                             # Different size
        modification_time: time,
        path: "/test/file.txt" # Same path
      )
      info1.same_file?(info2).should be_true
    end

    it "returns false for different paths" do
      time = Time.utc
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        path: "/test/file1.txt"
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        path: "/test/file2.txt" # Different path
      )
      info1.same_file?(info2).should be_false
    end

    it "inode/device takes priority over path" do
      time = Time.utc
      # Different paths but same inode/device = same file
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        inode: 12345_u64,
        device: 789_u64,
        path: "/test/file1.txt"
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        inode: 12345_u64,
        device: 789_u64,
        path: "/test/file2.txt" # Different path
      )
      info1.same_file?(info2).should be_true # inode/device wins
    end

    it "falls back to metadata when paths are not available" do
      time = Time.utc
      # No path, no inode/device - use metadata comparison
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        owner_id: "1000",
        group_id: "1000"
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        owner_id: "1000",
        group_id: "1000"
      )
      info1.same_file?(info2).should be_true
    end

    it "uses metadata fallback when only one has path" do
      time = Time.utc
      # One has path, one doesn't - fall back to metadata
      info1 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        owner_id: "1000",
        group_id: "1000",
        path: "/test/file.txt"
      )
      info2 = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 100_i64,
        modification_time: time,
        owner_id: "1000",
        group_id: "1000"
        # No path
      )
      info1.same_file?(info2).should be_true # Metadata match
    end
  end

  describe "new properties" do
    it "has flags property" do
      info = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 0_i64,
        modification_time: Time.utc,
        flags: File::Flags::None
      )
      info.flags.should eq(File::Flags::None)
    end

    it "has owner_id and group_id" do
      info = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 0_i64,
        modification_time: Time.utc,
        owner_id: "501",
        group_id: "20"
      )
      info.owner_id.should eq("501")
      info.group_id.should eq("20")
    end

    it "has inode and device properties" do
      info = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 0_i64,
        modification_time: Time.utc,
        inode: 12345_u64,
        device: 789_u64
      )
      info.inode.should eq(12345_u64)
      info.device.should eq(789_u64)
    end

    it "allows nil inode and device" do
      info = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 0_i64,
        modification_time: Time.utc
      )
      info.inode.should be_nil
      info.device.should be_nil
    end

    it "has path property" do
      info = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 0_i64,
        modification_time: Time.utc,
        path: "/test/file.txt"
      )
      info.path.should eq("/test/file.txt")
    end

    it "allows nil path" do
      info = VFS::FileInfo.new(
        type: File::Type::File,
        permissions: File::Permissions.new(0o644),
        size: 0_i64,
        modification_time: Time.utc
      )
      info.path.should be_nil
    end
  end
end
