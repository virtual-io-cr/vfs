require "sync/rw_lock"
require "../open_mode"
require "./memory/handle"

module VFS
  # Concurrency-safe in-memory filesystem provider.
  #
  # Backed by `Sync::RWLock` and `Atomic` counters with support for symlinks,
  # hard links (reference-counted inodes), permissions, timestamps, and optional
  # resource quotas (`max_file_size`, `max_total_bytes`, `max_entries`).
  #
  # Open handles behave as POSIX describes: all handles of a file share its
  # content, writes are visible to the others at once, and a handle stays with
  # its file when that is renamed, replaced, or deleted. The content of a deleted
  # file is freed, and stops counting against `max_total_bytes`, when the last
  # handle is closed.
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
    # Maximum allowed size in bytes for any single file, or `nil` if unlimited.
    def max_file_size : Int64?
      @usage.max_file_size
    end

    # Maximum allowed combined byte size across all stored files, or `nil` if unlimited.
    def max_total_bytes : Int64?
      @usage.max_total_bytes
    end

    # Maximum allowed count of files, symlinks, and directories, or `nil` if unlimited.
    getter max_entries : Int32?

    @lock : Sync::RWLock
    @files : Hash(String, MemoryNode) # path -> file (shared by hard links)
    @symlinks : Hash(String, String)  # symlink path -> target
    @dirs : Set(String)
    @dir_children : Hash(String, Set(String))
    @next_inode : Atomic(UInt64)
    @usage : MemoryUsage

    # Creates an empty in-memory filesystem with optional resource quotas.
    def initialize(
      max_file_size : Int64? = nil,
      max_total_bytes : Int64? = nil,
      @max_entries : Int32? = nil,
    )
      @lock = Sync::RWLock.new
      @files = {} of String => MemoryNode
      @symlinks = {} of String => String
      @dirs = Set(String).new
      @dirs.add("/") # Root always exists
      @dir_children = {} of String => Set(String)
      @dir_children["/"] = Set(String).new
      @next_inode = Atomic(UInt64).new(1_u64)
      @usage = MemoryUsage.new(max_file_size, max_total_bytes)
    end

    # Returns the current total number of file bytes stored in memory, including
    # deleted files that are still open.
    def total_bytes : Int64
      @usage.total
    end

    # === PRIMITIVES ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_path(path)
      parsed = OpenMode.parse(mode)
      node = parsed.create? ? @lock.write { create_unlocked(key, parsed) } : @lock.read { find_unlocked(key) }
      MemoryHandle.new(node, key, parsed)
    end

    # Returns an existing file with a reference added.
    private def find_unlocked(key : String) : MemoryNode
      node = @files[resolve_symlinks_unlocked(key)]?
      raise File::NotFoundError.new("File not found", file: key) unless node
      node.tap(&.retain)
    end

    # Returns the file to open with a reference added, creating it if necessary.
    private def create_unlocked(key : String, mode : OpenMode) : MemoryNode
      if mode.exclusive?
        check_missing_unlocked!(key)
      else
        key = resolve_symlinks_unlocked(key)
      end
      if node = @files[key]?
        node.truncate(0) if mode.truncate?
      else
        raise File::Error.new("Is a directory", file: key) if @dirs.includes?(key)
        ensure_parent_dirs_unlocked(key)
        check_entry_quota_unlocked!(1)
        node = @files[key] = MemoryNode.new(@next_inode.add(1_u64), @usage)
        add_to_parent_unlocked(key)
      end
      node.tap(&.retain)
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

        node = @files.delete(key)
        raise File::NotFoundError.new("File not found", file: key) unless node

        node.release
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
          raise File::Error.new("Is a directory", file: new_key) if @dirs.includes?(new_key)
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
          if @files.has_key?(new_key) || @symlinks.has_key?(new_key)
            raise File::Error.new("Not a directory", file: new_key)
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
          files_to_move = @files.keys.select(&.starts_with?(prefix))
          files_to_move.each do |file_path|
            new_file = "#{new_key}#{file_path[old_key.size..]}"
            if node = @files.delete(file_path)
              @files[new_file] = node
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
        node = @files[old_key]?
        raise File::NotFoundError.new("File not found", file: old_key) unless node
        raise File::Error.new("Is a directory", file: new_key) if @dirs.includes?(new_key)

        ensure_parent_dirs_unlocked(new_key)
        remove_existing_target_unlocked(new_key)
        @files[new_key] = node
        @files.delete(old_key)

        remove_from_parent_unlocked(old_key)
        add_to_parent_unlocked(new_key)
      end
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      key = normalize_path(path)
      @lock.write do
        resolved_key = resolve_symlinks_unlocked(key)
        node = @files[resolved_key]?
        raise File::NotFoundError.new("File not found", file: key) unless node
        node.permissions = permissions
      end
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      # No-op for memory filesystem (no ownership concept)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      key = normalize_path(path)
      @lock.write do
        resolved_key = resolve_symlinks_unlocked(key)
        node = @files[resolved_key]?
        raise File::NotFoundError.new("File not found", file: key) unless node
        node.modified = mtime
      end
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      @lock.write do
        resolved_old = resolve_symlinks_unlocked(old_key)
        node = @files[resolved_old]?
        raise File::NotFoundError.new("File not found", file: old_key) unless node

        check_missing_unlocked!(new_key)
        check_entry_quota_unlocked!(1)
        ensure_parent_dirs_unlocked(new_key)
        @files[new_key] = node
        node.retain
        add_to_parent_unlocked(new_key)
      end
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      target_str = old_path.to_s
      raise ArgumentError.new("Path contains null byte") if target_str.includes?('\0')
      new_key = normalize_path(new_path)

      @lock.write do
        check_missing_unlocked!(new_key)
        check_entry_quota_unlocked!(1)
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
        check_missing_unlocked!(key)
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

    private def check_missing_unlocked!(key : String) : Nil
      if @files.has_key?(key) || @symlinks.has_key?(key) || @dirs.includes?(key)
        raise File::AlreadyExistsError.new("File exists", file: key)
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

      if node = @files[key]?
        return node.info(key)
      elsif @dirs.includes?(key)
        return create_dir_info(key)
      end

      nil
    end

    private def remove_existing_target_unlocked(key : String) : Nil
      @files.delete(key).try(&.release)
      @symlinks.delete(key)
    end

    private def check_entry_quota_unlocked!(adding : Int32) : Nil
      if max = @max_entries
        current = @files.size + @symlinks.size + @dirs.size
        if current + adding > max
          raise IO::Error.from_os_error("Memory filesystem entry quota exceeded (max #{max} entries)", Errno::ENOSPC)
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
      raise File::NotFoundError.new("Not a directory", file: parent_str) if @files.has_key?(parent_str)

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

    def supports_exclusive_create? : Bool
      true
    end
  end
end
