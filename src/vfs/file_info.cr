module VFS
  # File metadata similar to `File::Info` for virtual filesystems.
  #
  # Compatible with the standard `File::Info` interface for common metadata
  # queries and identity comparisons across VFS providers.
  #
  # ```
  # vfs = VFS.memory
  # vfs.file.write("/hello.txt", "world")
  # info = vfs.file.info("/hello.txt")
  # info.file? # => true
  # info.size  # => 5
  # ```
  struct FileInfo
    # Type of the filesystem entry (file, directory, symlink, etc.).
    getter type : File::Type

    # POSIX permission bits of the entry.
    getter permissions : File::Permissions

    # Size of the entry in bytes.
    getter size : Int64

    # Last modification timestamp of the entry.
    getter modification_time : Time

    # Platform-specific file flags.
    getter flags : File::Flags

    # Owner identifier (typically numeric UID as a string).
    getter owner_id : String

    # Group identifier (typically numeric GID as a string).
    getter group_id : String

    # Inode number for `same_file?` comparison (populated by `LocalProvider`).
    getter inode : UInt64?

    # Device identifier for `same_file?` comparison (populated by `LocalProvider`).
    getter device : UInt64?

    # Normalized path used for `same_file?` comparison when inode/device are unavailable.
    getter path : String?

    # Creates a new `FileInfo` with the given metadata fields.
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

    # :nodoc:
    # Attributes of the open file behind *handle*, whatever path it has by now,
    # or nil if the handle cannot tell.
    def self.of_handle?(handle : IO, path : String) : FileInfo?
      return if handle.closed?
      case handle
      when ::File
        stat = uninitialized LibC::Stat
        return unless LibC.fstat(handle.fd, pointerof(stat)) == 0
        from_file_info(File::Info.new(stat), inode: stat.st_ino.to_u64!, device: stat.st_dev.to_u64!, path: path)
      when MemoryHandle then handle.info(path)
      when LowerHandle  then handle.info?
      end
    end

    # Returns `true` if this entry is a regular file.
    def file? : Bool
      @type.file?
    end

    # Returns `true` if this entry is a directory.
    def directory? : Bool
      @type.directory?
    end

    # Returns `true` if this entry is a symbolic link.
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
