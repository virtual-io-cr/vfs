require "sync/rw_lock"

module VFS
  # Concurrency-safe in-memory filesystem provider.
  #
  # Backed by `Sync::RWLock` and `Atomic` counters with support for symlinks,
  # hard links (reference-counted inodes), permissions, timestamps, and optional
  # resource quotas (`max_file_size`, `max_total_bytes`, `max_entries`).
  #
  # ```
  # provider = VFS::MemoryProvider.new(
  #   max_file_size: 1_048_576_i64,
  #   max_total_bytes: 10_485_760_i64,
  #   max_entries: 500,
  # )
  # vfs = VFS::FileSystem.new(provider)
  # vfs.file.write("/hello.txt", "world")
  # provider.total_bytes # => 5
  # ```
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
      getter path : String

      @buffer : IO::Memory
      @provider : MemoryProvider
      @max_file_size : Int64?
      @closed : Atomic(Bool)

      def initialize(@buffer : IO::Memory, @path : String, @provider : MemoryProvider, @max_file_size : Int64? = nil)
        @closed = Atomic(Bool).new(false)
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.read(slice)
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("Closed stream") if @closed.get
        if max = @max_file_size
          projected = Math.max(@buffer.size.to_i64, @buffer.pos.to_i64 + slice.size.to_i64)
          if projected > max
            raise IO::Error.new("File size quota exceeded (max #{max} bytes)")
          end
        end
        @buffer.write(slice)
      end

      def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.seek(offset, whence)
      end

      def pos : Int64
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.pos.to_i64
      end

      def pos=(value : Int) : Int
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.pos = value
        value
      end

      def tell : Int64
        pos
      end

      def rewind : Nil
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.rewind
      end

      def truncate(size : Int = 0) : Nil
        raise IO::Error.new("Closed stream") if @closed.get
        raise ArgumentError.new("Negative truncate size") if size < 0
        target = size.to_i64
        if (max = @max_file_size) && target > max
          raise IO::Error.new("File size quota exceeded (max #{max} bytes)")
        end

        cur_pos = @buffer.pos
        current = @buffer.to_slice
        new_buf = IO::Memory.new
        if target <= current.size
          new_buf.write(current[0, target.to_i32]) if target > 0
        else
          new_buf.write(current) unless current.empty?
          remaining = target - current.size
          zeros = Bytes.new(Math.min(remaining, 8192_i64).to_i32, 0_u8)
          while remaining > 0
            chunk = Math.min(remaining, zeros.size.to_i64).to_i32
            new_buf.write(zeros[0, chunk])
            remaining -= chunk
          end
        end
        new_buf.pos = Math.min(cur_pos.to_i64, target)
        @buffer = new_buf
        @provider.save_file(@path, @buffer.to_slice.dup)
      end

      def flush : Nil
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.flush
        @provider.save_file(@path, @buffer.to_slice.dup)
      end

      def close : Nil
        return if @closed.swap(true)
        @provider.save_file(@path, @buffer.to_slice.dup)
        @buffer.close
      end

      def closed? : Bool
        @closed.get
      end
    end

    # Maximum allowed size in bytes for any single file, or `nil` if unlimited.
    getter max_file_size : Int64?

    # Maximum allowed combined byte size across all stored files, or `nil` if unlimited.
    getter max_total_bytes : Int64?

    # Maximum allowed count of files, symlinks, and directories, or `nil` if unlimited.
    getter max_entries : Int32?

    @lock : Sync::RWLock
    @inodes : Hash(UInt64, MemFile)     # inode -> file data
    @file_inodes : Hash(String, UInt64) # path -> inode (for hard links)
    @symlinks : Hash(String, String)    # symlink path -> target
    @dirs : Set(String)
    @dir_children : Hash(String, Set(String))
    @next_inode : Atomic(UInt64)
    @total_bytes : Atomic(Int64)

    # Creates an empty in-memory filesystem with optional resource quotas.
    def initialize(
      @max_file_size : Int64? = nil,
      @max_total_bytes : Int64? = nil,
      @max_entries : Int32? = nil,
    )
      @lock = Sync::RWLock.new
      @inodes = {} of UInt64 => MemFile
      @file_inodes = {} of String => UInt64
      @symlinks = {} of String => String
      @dirs = Set(String).new
      @dirs.add("/") # Root always exists
      @dir_children = {} of String => Set(String)
      @dir_children["/"] = Set(String).new
      @next_inode = Atomic(UInt64).new(1_u64)
      @total_bytes = Atomic(Int64).new(0_i64)
    end

    # Returns the current total number of file bytes stored in memory.
    def total_bytes : Int64
      @total_bytes.get
    end

    # === PRIMITIVES ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_path(path)
      clean_mode = mode.delete('b')

      case clean_mode
      when "r"
        @lock.read do
          resolved_key = resolve_symlinks_unlocked(key)
          inode_num = @file_inodes[resolved_key]?
          raise File::NotFoundError.new("File not found", file: key) unless inode_num
          mem_file = @inodes[inode_num]
          IO::Memory.new(mem_file.content.dup, writable: false)
        end
      when "w", "w+"
        resolved_key = @lock.write do
          rk = resolve_symlinks_unlocked(key)
          ensure_parent_dirs_unlocked(rk)
          rk
        end
        buffer = IO::Memory.new
        MemFileIO.new(buffer, resolved_key, self, @max_file_size)
      when "a", "a+"
        resolved_key, existing = @lock.write do
          rk = resolve_symlinks_unlocked(key)
          ensure_parent_dirs_unlocked(rk)
          inode_num = @file_inodes[rk]?
          data = inode_num ? @inodes[inode_num].content.dup : nil
          {rk, data}
        end
        buffer = IO::Memory.new
        buffer.write(existing) if existing
        buffer.seek(0, IO::Seek::End)
        MemFileIO.new(buffer, resolved_key, self, @max_file_size)
      when "r+"
        resolved_key, existing = @lock.read do
          rk = resolve_symlinks_unlocked(key)
          inode_num = @file_inodes[rk]?
          raise File::NotFoundError.new("File not found", file: key) unless inode_num
          {rk, @inodes[inode_num].content.dup}
        end
        buffer = IO::Memory.new
        buffer.write(existing)
        buffer.seek(0, IO::Seek::Set)
        MemFileIO.new(buffer, resolved_key, self, @max_file_size)
      else
        raise ArgumentError.new("Unknown mode: #{mode}")
      end
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) || raise File::NotFoundError.new("Not found", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      key = normalize_path(path)
      @lock.read do
        info_unlocked?(key, follow_symlinks)
      end
    end

    def delete_file(path : Path | String) : Nil
      key = normalize_path(path)

      @lock.write do
        if @symlinks.has_key?(key)
          @symlinks.delete(key)
          remove_from_parent_unlocked(key)
          return
        end

        inode_num = @file_inodes[key]?
        raise File::NotFoundError.new("File not found", file: key) unless inode_num

        unlink_file_inode_unlocked(key, inode_num)
        remove_from_parent_unlocked(key)
      end
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)
      return if old_key == new_key

      @lock.write do
        # Handle symlink rename
        if target = @symlinks[old_key]?
          ensure_parent_dirs_unlocked(new_key)
          remove_existing_target_unlocked(new_key)
          @symlinks[new_key] = target
          @symlinks.delete(old_key)
          remove_from_parent_unlocked(old_key)
          add_to_parent_unlocked(new_key)
          return
        end

        # Handle directory rename
        if @dirs.includes?(old_key)
          raise File::Error.new("Cannot rename root directory", file: old_key) if old_key == "/"
          if new_key.starts_with?("#{old_key}/")
            raise File::Error.new("Cannot rename directory into itself", file: old_key)
          end
          if @dirs.includes?(new_key) && !(@dir_children[new_key]?.try(&.empty?) != false)
            raise File::Error.new("Target directory not empty", file: new_key)
          end

          ensure_parent_dirs_unlocked(new_key)
          prefix = "#{old_key}/"

          # Move directories
          dirs_to_move = @dirs.select { |dir| dir == old_key || dir.starts_with?(prefix) }
          dirs_to_move.each do |dir|
            new_dir = dir == old_key ? new_key : "#{new_key}#{dir[old_key.size..]}"
            @dirs.delete(dir)
            @dirs.add(new_dir)
            if children_set = @dir_children.delete(dir)
              @dir_children[new_dir] = children_set
            end
          end

          # Move files under directory
          files_to_move = @file_inodes.keys.select(&.starts_with?(prefix))
          files_to_move.each do |file_path|
            new_file = "#{new_key}#{file_path[old_key.size..]}"
            if inode = @file_inodes.delete(file_path)
              @file_inodes[new_file] = inode
            end
          end

          # Move symlinks under directory
          symlinks_to_move = @symlinks.keys.select(&.starts_with?(prefix))
          symlinks_to_move.each do |symlink_path|
            new_symlink = "#{new_key}#{symlink_path[old_key.size..]}"
            if target = @symlinks.delete(symlink_path)
              @symlinks[new_symlink] = target
            end
          end

          remove_from_parent_unlocked(old_key)
          add_to_parent_unlocked(new_key)
          return
        end

        # Handle file rename
        inode_num = @file_inodes[old_key]?
        raise File::NotFoundError.new("File not found", file: old_key) unless inode_num

        ensure_parent_dirs_unlocked(new_key)
        remove_existing_target_unlocked(new_key)
        @file_inodes[new_key] = inode_num
        @file_inodes.delete(old_key)

        remove_from_parent_unlocked(old_key)
        add_to_parent_unlocked(new_key)
      end
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      key = normalize_path(path)
      @lock.write do
        resolved_key = resolve_symlinks_unlocked(key)
        inode_num = @file_inodes[resolved_key]?
        raise File::NotFoundError.new("File not found", file: key) unless inode_num
        @inodes[inode_num].permissions = permissions
      end
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      # No-op for memory filesystem (no ownership concept)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      key = normalize_path(path)
      @lock.write do
        resolved_key = resolve_symlinks_unlocked(key)
        inode_num = @file_inodes[resolved_key]?
        raise File::NotFoundError.new("File not found", file: key) unless inode_num
        mem_file = @inodes[inode_num]
        mem_file.atime = atime
        mem_file.mtime = mtime
      end
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      @lock.write do
        resolved_old = resolve_symlinks_unlocked(old_key)
        inode_num = @file_inodes[resolved_old]?
        raise File::NotFoundError.new("File not found", file: old_key) unless inode_num

        check_entry_quota_unlocked!(1) unless @file_inodes.has_key?(new_key)
        ensure_parent_dirs_unlocked(new_key)
        remove_existing_target_unlocked(new_key)
        @file_inodes[new_key] = inode_num
        @inodes[inode_num].link_count += 1
        add_to_parent_unlocked(new_key)
      end
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      target_str = old_path.to_s
      raise ArgumentError.new("Path contains null byte") if target_str.includes?('\0')
      new_key = normalize_path(new_path)

      @lock.write do
        check_entry_quota_unlocked!(1) unless @symlinks.has_key?(new_key)
        ensure_parent_dirs_unlocked(new_key)
        @symlinks[new_key] = target_str
        add_to_parent_unlocked(new_key)
      end
    end

    def readlink(path : Path | String) : String
      key = normalize_path(path)
      @lock.read do
        target = @symlinks[key]?
        raise File::NotFoundError.new("Not a symlink", file: key) unless target
        target
      end
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      key = normalize_path(path)
      @lock.write do
        raise File::AlreadyExistsError.new("Directory already exists", file: key) if @dirs.includes?(key)
        check_entry_quota_unlocked!(1)
        ensure_parent_dirs_unlocked(key)
        @dirs.add(key)
        @dir_children[key] = Set(String).new
        add_to_parent_unlocked(key)
      end
    end

    def rmdir(path : Path | String) : Nil
      key = normalize_path(path)
      @lock.write do
        raise File::NotFoundError.new("Directory not found", file: key) unless @dirs.includes?(key)
        raise File::Error.new("Cannot remove root directory", file: key) if key == "/"

        children_set = @dir_children[key]?
        if children_set && !children_set.empty?
          raise File::Error.new("Directory not empty", file: key)
        end

        @dirs.delete(key)
        @dir_children.delete(key)
        remove_from_parent_unlocked(key)
      end
    end

    # Override mkdir_p for better performance - use direct hash lookups under write lock
    def mkdir_p(path : Path | String, mode : File::Permissions = File::Permissions.new(0o777)) : Nil
      key = normalize_path(path)

      @lock.write do
        return if @dirs.includes?(key)

        paths_to_create = [] of String
        current = Path.new(key)

        while current && current.to_s != "/"
          current_str = current.to_s
          if @dirs.includes?(current_str)
            break
          else
            paths_to_create << current_str
          end
          current = current.parent
        end

        check_entry_quota_unlocked!(paths_to_create.size)

        paths_to_create.reverse_each do |path_to_create|
          @dirs.add(path_to_create)
          @dir_children[path_to_create] = Set(String).new
          add_to_parent_unlocked(path_to_create)
        end
      end
    end

    def entries(path : Path | String) : Array(String)
      key = normalize_path(path)
      @lock.read do
        resolved_key = resolve_symlinks_unlocked(key)
        raise File::NotFoundError.new("Directory not found", file: key) unless @dirs.includes?(resolved_key)
        children_set = @dir_children[resolved_key]? || Set(String).new
        [".", ".."] + children_set.to_a
      end
    end

    def temp_directory : String
      @lock.write do
        unless @dirs.includes?("/tmp")
          @dirs.add("/tmp")
          @dir_children["/tmp"] ||= Set(String).new
          add_to_parent_unlocked("/tmp")
        end
      end
      "/tmp"
    end

    # Override symlink? to check symlinks hash
    def symlink?(path : Path | String) : Bool
      key = normalize_path(path)
      @lock.read { @symlinks.has_key?(key) }
    end

    # === PROTECTED / INTERNAL HELPERS ===

    # :nodoc:
    protected def save_file(path : String, content : Bytes) : Nil
      if (max = @max_file_size) && content.size.to_i64 > max
        raise IO::Error.new("File size quota exceeded (max #{max} bytes)")
      end

      @lock.write do
        if inode_num = @file_inodes[path]?
          mem_file = @inodes[inode_num]
          delta = content.size.to_i64 - mem_file.content.size.to_i64
          if (max_total = @max_total_bytes) && (@total_bytes.get + delta) > max_total
            raise IO::Error.new("Memory filesystem total size quota exceeded (max #{max_total} bytes)")
          end
          mem_file.content = content
          mem_file.mtime = Time.utc
          @total_bytes.add(delta)
        else
          check_entry_quota_unlocked!(1)
          if (max_total = @max_total_bytes) && (@total_bytes.get + content.size.to_i64) > max_total
            raise IO::Error.new("Memory filesystem total size quota exceeded (max #{max_total} bytes)")
          end
          inode_num = @next_inode.add(1_u64)
          mem_file = MemFile.new(content: content)
          mem_file.mtime = Time.utc
          @inodes[inode_num] = mem_file
          @file_inodes[path] = inode_num
          @total_bytes.add(content.size.to_i64)
          add_to_parent_unlocked(path)
        end
      end
    end

    private def info_unlocked?(key : String, follow_symlinks : Bool) : VFS::FileInfo?
      if @symlinks.has_key?(key)
        if follow_symlinks
          resolved_key = resolve_symlinks_unlocked(key)
          return info_unlocked?(resolved_key, follow_symlinks: true)
        else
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

      if inode_num = @file_inodes[key]?
        mem_file = @inodes[inode_num]
        return create_file_info(mem_file, File::Type::File, key, inode_num)
      elsif @dirs.includes?(key)
        return create_dir_info(key)
      end

      nil
    end

    private def unlink_file_inode_unlocked(key : String, inode_num : UInt64) : Nil
      mem_file = @inodes[inode_num]
      mem_file.link_count -= 1
      if mem_file.link_count <= 0
        @total_bytes.sub(mem_file.content.size.to_i64)
        @inodes.delete(inode_num)
      end
      @file_inodes.delete(key)
    end

    private def remove_existing_target_unlocked(key : String) : Nil
      if old_inode = @file_inodes[key]?
        unlink_file_inode_unlocked(key, old_inode)
      end
      @symlinks.delete(key)
    end

    private def check_entry_quota_unlocked!(adding : Int32) : Nil
      if max = @max_entries
        current = @file_inodes.size + @symlinks.size + @dirs.size
        if current + adding > max
          raise IO::Error.new("Memory filesystem entry quota exceeded (max #{max} entries)")
        end
      end
    end

    # Resolve symlinks in a path, with cycle detection (caller must hold lock)
    private def resolve_symlinks_unlocked(path : String, max_depth : Int32 = 40) : String
      resolved = path
      depth = 0

      while @symlinks.has_key?(resolved) && depth < max_depth
        target = @symlinks[resolved]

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

    private def normalize_path(path : Path | String) : String
      str = path.to_s
      raise ArgumentError.new("Path contains null byte") if str.includes?('\0')
      p = Path.new(str).normalize.to_s
      p == "" ? "/" : p
    end

    private def ensure_parent_dirs_unlocked(path : String) : Nil
      parent = Path.new(path).parent
      return unless parent

      parent_str = parent.to_s
      return if parent_str == "/"
      return if @dirs.includes?(parent_str)

      ensure_parent_dirs_unlocked(parent_str)
      check_entry_quota_unlocked!(1)
      @dirs.add(parent_str)
      @dir_children[parent_str] = Set(String).new
      add_to_parent_unlocked(parent_str)
    end

    private def add_to_parent_unlocked(path : String) : Nil
      return if path == "/"
      parent_path = Path.new(path).parent.try(&.to_s) || "/"
      basename = Path.new(path).basename
      @dir_children[parent_path] ||= Set(String).new
      @dir_children[parent_path].add(basename)
    end

    private def remove_from_parent_unlocked(path : String) : Nil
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
        device: 0_u64,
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

    def supports_symlinks? : Bool
      true
    end

    def supports_hard_links? : Bool
      true
    end
  end
end
