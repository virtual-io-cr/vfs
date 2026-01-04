module VFS
  # MemoryProvider implements an in-memory filesystem.
  # Safe default - won't touch the real filesystem.
  class MemoryProvider < Provider
    # In-memory file storage with reference counting for hard links
    private class MemFile
      property content : Bytes
      property permissions : File::Permissions
      property atime : Time
      property mtime : Time
      property link_count : Int32

      def initialize(@content = Bytes.empty, @permissions = File::Permissions.new(0o644))
        @atime = @mtime = Time.utc
        @link_count = 1
      end
    end

    # Wrapper IO for writing to memory
    private class MemFileIO < IO
      def initialize(@buffer : IO::Memory, @path : String, @provider : MemoryProvider)
      end

      def read(slice : Bytes) : Int32
        @buffer.read(slice)
      end

      def write(slice : Bytes) : Nil
        @buffer.write(slice)
      end

      def close : Nil
        # Save content to provider on close
        @provider.save_file(@path, @buffer.to_slice)
        @buffer.close
      end

      def closed? : Bool
        @buffer.closed?
      end

      def flush : Nil
        @buffer.flush
      end
    end

    @inodes : Hash(UInt64, MemFile)     # inode -> file data
    @file_inodes : Hash(String, UInt64) # path -> inode (for hard links)
    @symlinks : Hash(String, String)    # symlink path -> target
    @dirs : Set(String)
    @dir_children : Hash(String, Set(String))
    @next_inode : UInt64

    def initialize
      @inodes = {} of UInt64 => MemFile
      @file_inodes = {} of String => UInt64
      @symlinks = {} of String => String
      @dirs = Set(String).new
      @dirs.add("/") # Root always exists
      @dir_children = {} of String => Set(String)
      @dir_children["/"] = Set(String).new
      @next_inode = 1_u64
    end

    # === PRIMITIVES ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_path(path)
      # Follow symlinks for file operations
      resolved_key = resolve_symlinks(key)

      case mode
      when "r"
        inode_num = @file_inodes[resolved_key]?
        raise File::NotFoundError.new("File not found", file: key) unless inode_num
        mem_file = @inodes[inode_num]
        IO::Memory.new(mem_file.content)
      when "w"
        ensure_parent_dirs(key)
        buffer = IO::Memory.new
        MemFileIO.new(buffer, key, self)
      when "a"
        ensure_parent_dirs(key)
        inode_num = @file_inodes[resolved_key]?
        mem_file = inode_num ? @inodes[inode_num] : nil
        buffer = IO::Memory.new
        buffer.write(mem_file.content) if mem_file
        buffer.seek(0, IO::Seek::End)
        MemFileIO.new(buffer, key, self)
      when "r+"
        inode_num = @file_inodes[resolved_key]?
        raise File::NotFoundError.new("File not found", file: key) unless inode_num
        mem_file = @inodes[inode_num]
        buffer = IO::Memory.new
        buffer.write(mem_file.content)
        buffer.seek(0, IO::Seek::Set)
        MemFileIO.new(buffer, key, self)
      when "w+"
        ensure_parent_dirs(key)
        buffer = IO::Memory.new
        MemFileIO.new(buffer, key, self)
      when "a+"
        ensure_parent_dirs(key)
        inode_num = @file_inodes[resolved_key]?
        mem_file = inode_num ? @inodes[inode_num] : nil
        buffer = IO::Memory.new
        buffer.write(mem_file.content) if mem_file
        buffer.seek(0, IO::Seek::End)
        MemFileIO.new(buffer, key, self)
      else
        raise ArgumentError.new("Unknown mode: #{mode}")
      end
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) || raise File::NotFoundError.new("Not found", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      key = normalize_path(path)

      # Check if it's a symlink
      if @symlinks.has_key?(key)
        if follow_symlinks
          # Follow the symlink and get info for the target
          resolved_key = resolve_symlinks(key)
          return info?(resolved_key, follow_symlinks: true)
        else
          # Return info about the symlink itself
          target = @symlinks[key]
          return VFS::FileInfo.new(
            type: File::Type::Symlink,
            permissions: File::Permissions.new(0o777),
            size: target.bytesize.to_i64,
            modification_time: Time.utc,
            flags: File::Flags::None,
            owner_id: "0",
            group_id: "0",
            path: key
          )
        end
      end

      # Check if it's a file
      if inode_num = @file_inodes[key]?
        mem_file = @inodes[inode_num]
        return create_file_info(mem_file, File::Type::File, key, inode_num)
      elsif @dirs.includes?(key)
        # Directory exists
        return create_dir_info(key)
      end

      nil
    end

    def delete_file(path : Path | String) : Nil
      key = normalize_path(path)

      # If it's a symlink, just delete the symlink
      if @symlinks.has_key?(key)
        @symlinks.delete(key)
        remove_from_parent(key)
        return
      end

      # Otherwise delete the file
      inode_num = @file_inodes[key]?
      raise File::NotFoundError.new("File not found", file: key) unless inode_num

      mem_file = @inodes[inode_num]
      mem_file.link_count -= 1

      # Only delete inode data if no more links
      if mem_file.link_count <= 0
        @inodes.delete(inode_num)
      end

      @file_inodes.delete(key)
      remove_from_parent(key)
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      # Handle symlink rename
      if target = @symlinks[old_key]?
        ensure_parent_dirs(new_key)
        @symlinks[new_key] = target
        @symlinks.delete(old_key)
        remove_from_parent(old_key)
        add_to_parent(new_key)
        return
      end

      # Handle file rename
      inode_num = @file_inodes[old_key]?
      raise File::NotFoundError.new("File not found", file: old_key) unless inode_num

      ensure_parent_dirs(new_key)
      @file_inodes[new_key] = inode_num
      @file_inodes.delete(old_key)

      # Update parent directory children
      remove_from_parent(old_key)
      add_to_parent(new_key)
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      key = normalize_path(path)
      resolved_key = resolve_symlinks(key)
      inode_num = @file_inodes[resolved_key]?
      raise File::NotFoundError.new("File not found", file: key) unless inode_num
      mem_file = @inodes[inode_num]
      mem_file.permissions = permissions
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      # No-op for memory filesystem (no ownership concept)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      key = normalize_path(path)
      resolved_key = resolve_symlinks(key)
      inode_num = @file_inodes[resolved_key]?
      raise File::NotFoundError.new("File not found", file: key) unless inode_num
      mem_file = @inodes[inode_num]
      mem_file.atime = atime
      mem_file.mtime = mtime
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      # Follow symlinks to find the actual file
      resolved_old = resolve_symlinks(old_key)

      # Get the inode for the old file
      inode_num = @file_inodes[resolved_old]?
      raise File::NotFoundError.new("File not found", file: old_key) unless inode_num

      # Create new link pointing to same inode
      ensure_parent_dirs(new_key)
      @file_inodes[new_key] = inode_num

      # Increment link count
      mem_file = @inodes[inode_num]
      mem_file.link_count += 1

      # Add to parent directory
      add_to_parent(new_key)
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      # old_path is the target, new_path is the symlink location
      new_key = normalize_path(new_path)

      # Store the target path as-is (can be relative or absolute)
      ensure_parent_dirs(new_key)
      @symlinks[new_key] = old_path.to_s

      # Add to parent directory
      add_to_parent(new_key)
    end

    def readlink(path : Path | String) : String
      key = normalize_path(path)
      target = @symlinks[key]?
      raise File::NotFoundError.new("Not a symlink", file: key) unless target
      target
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      key = normalize_path(path)
      raise File::AlreadyExistsError.new("Directory already exists", file: key) if @dirs.includes?(key)
      ensure_parent_dirs(key)
      @dirs.add(key)
      @dir_children[key] = Set(String).new
      add_to_parent(key)
    end

    def rmdir(path : Path | String) : Nil
      key = normalize_path(path)
      raise File::NotFoundError.new("Directory not found", file: key) unless @dirs.includes?(key)

      # Check if directory is empty
      unless children(key).empty?
        raise File::Error.new("Directory not empty", file: key)
      end

      @dirs.delete(key)
      @dir_children.delete(key)
      remove_from_parent(key)
    end

    # Override mkdir_p for better performance - use direct hash lookups
    def mkdir_p(path : Path | String, mode : File::Permissions = File::Permissions.new(0o777)) : Nil
      key = normalize_path(path)

      # Quick check: already exists?
      return if @dirs.includes?(key)

      # Collect all parent paths that need to be created
      paths_to_create = [] of String
      current = Path.new(key)

      while current && current.to_s != "/"
        current_str = current.to_s
        # Direct hash lookup instead of calling directory?()
        if @dirs.includes?(current_str)
          break # Found an existing parent, stop here
        else
          paths_to_create << current_str
        end
        current = current.parent
      end

      # Create directories bottom-up (parent first)
      paths_to_create.reverse_each do |path_to_create|
        @dirs.add(path_to_create)
        @dir_children[path_to_create] = Set(String).new
        add_to_parent(path_to_create)
      end
    end

    def entries(path : Path | String) : Array(String)
      key = normalize_path(path)
      raise File::NotFoundError.new("Directory not found", file: key) unless @dirs.includes?(key)

      # O(1) lookup instead of O(n) iteration!
      children_set = @dir_children[key]? || Set(String).new
      [".", ".."] + children_set.to_a
    end

    def temp_directory : String
      # Ensure /tmp exists
      @dirs.add("/tmp")
      "/tmp"
    end

    # Override symlink? to check symlinks hash
    def symlink?(path : Path | String) : Bool
      key = normalize_path(path)
      @symlinks.has_key?(key)
    end

    # === HELPERS ===

    # Resolve symlinks in a path, with cycle detection
    private def resolve_symlinks(path : String, max_depth : Int32 = 40) : String
      resolved = path
      depth = 0

      while @symlinks.has_key?(resolved) && depth < max_depth
        target = @symlinks[resolved]

        # Handle relative symlinks
        if target.starts_with?('/')
          resolved = normalize_path(target)
        else
          parent = Path.new(resolved).parent
          resolved = normalize_path(Path.new(parent || "/", target))
        end

        depth += 1
      end

      if depth >= max_depth && @symlinks.has_key?(resolved)
        raise File::Error.new("Too many levels of symbolic links", file: path)
      end

      resolved
    end

    protected def save_file(path : String, content : Bytes) : Nil
      if inode_num = @file_inodes[path]?
        # Updating existing file
        mem_file = @inodes[inode_num]
        mem_file.content = content
        mem_file.mtime = Time.utc
      else
        # Creating new file
        inode_num = @next_inode
        @next_inode += 1
        mem_file = MemFile.new(content: content)
        mem_file.mtime = Time.utc
        @inodes[inode_num] = mem_file
        @file_inodes[path] = inode_num

        # Add to parent directory children if new file
        add_to_parent(path)
      end
    end

    private def normalize_path(path : Path | String) : String
      p = Path.new(path).normalize.to_s
      p == "" ? "/" : p
    end

    private def ensure_parent_dirs(path : String) : Nil
      parent = Path.new(path).parent
      return unless parent

      parent_str = parent.to_s
      return if parent_str == "/"
      return if @dirs.includes?(parent_str)

      ensure_parent_dirs(parent_str)
      @dirs.add(parent_str)
      @dir_children[parent_str] = Set(String).new
      add_to_parent(parent_str)
    end

    private def add_to_parent(path : String) : Nil
      return if path == "/"
      parent_path = Path.new(path).parent.try(&.to_s) || "/"
      basename = Path.new(path).basename
      @dir_children[parent_path] ||= Set(String).new
      @dir_children[parent_path].add(basename)
    end

    private def remove_from_parent(path : String) : Nil
      return if path == "/"
      parent_path = Path.new(path).parent.try(&.to_s) || "/"
      basename = Path.new(path).basename
      @dir_children[parent_path]?.try(&.delete(basename))
    end

    private def create_file_info(mem_file : MemFile, type : File::Type, path : String, inode : UInt64) : VFS::FileInfo
      VFS::FileInfo.new(
        type: type,
        permissions: mem_file.permissions,
        size: mem_file.content.size.to_i64,
        modification_time: mem_file.mtime,
        flags: File::Flags::None,
        owner_id: "0",
        group_id: "0",
        inode: inode,
        device: 0_u64, # All files in memory are on same "device"
        path: path
      )
    end

    private def create_dir_info(path : String) : VFS::FileInfo
      VFS::FileInfo.new(
        type: File::Type::Directory,
        permissions: File::Permissions.new(0o755),
        size: 0_i64,
        modification_time: Time.utc,
        flags: File::Flags::None,
        owner_id: "0",
        group_id: "0",
        path: path
      )
    end

    # === CAPABILITY OVERRIDES ===
    # MemoryProvider supports symlinks and hard links, but not locking or fsync
    # chown is a no-op (doesn't raise)

    def supports_symlinks? : Bool
      true
    end

    def supports_hard_links? : Bool
      true
    end
  end
end
