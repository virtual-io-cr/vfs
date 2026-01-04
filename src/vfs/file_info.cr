module VFS
  # FileInfo provides file metadata similar to File::Info but works with virtual filesystems.
  # Compatible with File::Info interface for most common operations.
  struct FileInfo
    getter type : File::Type
    getter permissions : File::Permissions
    getter size : Int64
    getter modification_time : Time
    getter flags : File::Flags
    getter owner_id : String
    getter group_id : String
    # For same_file? comparison - populated by LocalProvider
    getter inode : UInt64?
    getter device : UInt64?
    # Path for reliable same_file? comparison when inode/device not available
    getter path : String?

    def initialize(
      @type : File::Type,
      @permissions : File::Permissions,
      @size : Int64,
      @modification_time : Time,
      @flags : File::Flags = File::Flags::None,
      @owner_id : String = "0",
      @group_id : String = "0",
      @inode : UInt64? = nil,
      @device : UInt64? = nil,
      @path : String? = nil,
    )
    end

    # Create from a real File::Info (for LocalProvider)
    def self.from_file_info(info : File::Info, inode : UInt64? = nil, device : UInt64? = nil, path : String? = nil) : FileInfo
      new(
        type: info.type,
        permissions: info.permissions,
        size: info.size,
        modification_time: info.modification_time,
        flags: info.flags,
        owner_id: info.owner_id,
        group_id: info.group_id,
        inode: inode,
        device: device,
        path: path
      )
    end

    # Convenience methods matching File::Info
    def file? : Bool
      @type.file?
    end

    def directory? : Bool
      @type.directory?
    end

    def symlink? : Bool
      @type.symlink?
    end

    # Compare if two FileInfo represent the same file
    # Uses 3-tier comparison: inode/device (priority 1), path (priority 2), metadata (priority 3)
    def same_file?(other : FileInfo) : Bool
      # Priority 1: inode/device (most reliable, LocalProvider)
      if (i1 = @inode) && (d1 = @device) && (i2 = other.inode) && (d2 = other.device)
        return i1 == i2 && d1 == d2
      end

      # Priority 2: path comparison (when both have paths)
      if (p1 = @path) && (p2 = other.path)
        return p1 == p2
      end

      # Priority 3: metadata fallback (least reliable)
      @type == other.type &&
        @size == other.size &&
        @modification_time == other.modification_time &&
        @owner_id == other.owner_id &&
        @group_id == other.group_id
    end
  end
end
