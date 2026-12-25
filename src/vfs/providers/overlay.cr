require "json"
require "sync/rw_lock"
require "weak_ref"
require "../open_mode"
require "./overlay/lower_handle"

module VFS
  # Union/overlay filesystem provider layering a writable `upper` provider over
  # a read-only `lower` provider.
  #
  # Similar to Linux OverlayFS, supporting:
  # - Copy-on-write semantics when modifying lower-layer files
  # - Whiteouts to hide deleted lower-layer files and directories
  # - Opaque directories that completely mask lower-layer children
  # - Directory entry merging across layers
  # - Optional JSON persistence of whiteout/opaque metadata via `metadata_path`
  #
  # Open handles of a file see each other's writes and survive renaming and
  # deleting it, provided that those of the upper layer do. This includes files
  # opened for reading while they were still in the lower layer.
  #
  # ```
  # upper = VFS::MemoryProvider.new
  # lower = VFS::LocalProvider.new("/etc/defaults")
  # vfs = VFS.overlay(upper, lower)
  #
  # vfs.file.read("/app.conf")              # reads from lower
  # vfs.file.write("/app.conf", "override") # writes to upper
  # ```
  class OverlayProvider < Provider
    # :nodoc:
    MAX_CACHE_SIZE = 4096

    # :nodoc:
    MAX_SYMLINK_DEPTH = 40

    # Writable upper-layer provider.
    getter upper : Provider

    # Read-only lower-layer provider.
    getter lower : Provider

    @lock : Sync::RWLock

    # Paths that have been deleted (hides lower layer files)
    @whiteouts : Set(String)

    # Whiteouts indexed by parent directory for O(1) directory listing
    @whiteouts_by_parent : Hash(String, Set(String))

    # Directories that completely hide lower layer contents
    @opaque_dirs : Set(String)

    # Optional path inside `#upper` where whiteout/opaque metadata is persisted as JSON.
    property metadata_path : String?

    # Bounded caches (only mutated under write lock; read safely under read lock)
    @whiteout_cache : Hash(String, Bool)
    @opaque_cache : Hash(String, Bool)

    # Open handles of files that have not been copied to the upper layer.
    @lower_handles = {} of String => Array(WeakRef(LowerHandle))

    # Creates an overlay layering `upper` (read-write) over `lower` (read-only).
    # If `metadata_path` is given and exists in `upper`, saved whiteouts and
    # opaque directory markers are loaded automatically.
    def initialize(@upper : Provider, @lower : Provider, @metadata_path : String? = nil)
      @lock = Sync::RWLock.new
      @whiteouts = Set(String).new
      @whiteouts_by_parent = {} of String => Set(String)
      @opaque_dirs = Set(String).new
      @whiteout_cache = {} of String => Bool
      @opaque_cache = {} of String => Bool
      load_metadata if @metadata_path
    end

    # === FILE I/O ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_path(path)
      parsed = OpenMode.parse(mode)
      @lock.write do
        if parsed.exclusive?
          open_exclusive_unlocked(key, mode)
        elsif parsed.write?
          open_for_write_unlocked(resolve_links_unlocked(key), mode, parsed)
        else
          open_readonly_unlocked(resolve_links_unlocked(key), mode)
        end
      end
    end

    private def open_readonly_unlocked(key : String, mode : String) : IO
      return @upper.open(key, mode) if @upper.exists?(key)
      raise File::NotFoundError.new("File not found", file: key) if whited_out_unlocked?(key)
      raise File::NotFoundError.new("File not found", file: key) unless @lower.exists?(key)
      handle = LowerHandle.new(@lower.open(key, mode), key)
      handles = @lower_handles[key] ||= [] of WeakRef(LowerHandle)
      handles.reject! { |reference| reference.value.nil? || reference.value.try(&.closed?) }
      handles << WeakRef.new(handle)
      handle
    end

    private def open_exclusive_unlocked(key : String, mode : String) : IO
      raise File::AlreadyExistsError.new("File exists", file: key) if lookup_unlocked(key)
      ensure_parent_dirs_unlocked(key)
      io = @upper.open(key, mode)
      remove_whiteout_unlocked(key)
      io
    end

    private def open_for_write_unlocked(key : String, mode : String, parsed : OpenMode) : IO
      in_lower = !@upper.exists?(key) && !whited_out_unlocked?(key) && @lower.exists?(key)
      unless parsed.create? || in_lower || exists_unlocked?(key)
        raise File::NotFoundError.new("File not found", file: key)
      end

      ensure_parent_dirs_unlocked(key)
      copy_to_upper_unlocked(key) if in_lower && !parsed.truncate?
      io = @upper.open(key, mode)
      # Only now, or a failure would bring back a deleted file.
      remove_whiteout_unlocked(key)
      move_lower_handles_unlocked(key) if in_lower && parsed.truncate?
      io
    end

    # Lets handles opened from the lower layer continue with the copy of their
    # file that has just been made in the upper layer.
    private def move_lower_handles_unlocked(key : String) : Nil
      @lower_handles.delete(key).try &.each do |reference|
        handle = reference.value
        handle.move(@upper.open(key, "r")) if handle && !handle.closed?
      end
    end

    # === FILE METADATA ===

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) || raise File::NotFoundError.new("Not found", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      key = normalize_path(path)
      @lock.read do
        info_unlocked?(key, follow_symlinks, Set(String).new, 0)
      end
    end

    # Attributes of the entry at *key* itself, which may be a symbolic link.
    private def lookup_unlocked(key : String) : VFS::FileInfo?
      info_unlocked?(key, false, Set(String).new, 0)
    end

    private def info_unlocked?(
      key : String,
      follow_symlinks : Bool,
      visited : Set(String),
      depth : Int32,
    ) : VFS::FileInfo?
      if follow_symlinks && symlink_in_overlay_unlocked?(key)
        if depth >= MAX_SYMLINK_DEPTH || visited.includes?(key)
          raise File::Error.new("Too many levels of symbolic links", file: key)
        end
        visited.add(key)
        target = resolve_symlink_unlocked(key)
        return info_unlocked?(target, true, visited, depth + 1)
      end

      if result = @upper.info?(key, follow_symlinks: false)
        return result
      end

      return if whited_out_unlocked?(key)

      if result = @lower.info?(key, follow_symlinks: false)
        return result
      end

      if merged_directory_unlocked?(key)
        return VFS::FileInfo.new(
          type: File::Type::Directory,
          permissions: File::Permissions.new(0o755),
          size: 0_i64,
          modification_time: Time.utc,
          flags: File::Flags::None,
          owner_id: "0",
          group_id: "0",
          path: key
        )
      end

      nil
    end

    # === FILE OPERATIONS ===

    def delete_file(path : Path | String) : Nil
      key = normalize_path(path)

      @lock.write do
        raise File::NotFoundError.new("File not found", file: key) unless lookup_unlocked(key)
        @upper.delete_file(key) if entry_in?(@upper, key)
        add_whiteout_unlocked(key) if entry_in?(@lower, key)
      end
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)
      return if old_key == new_key

      @lock.write do
        source = lookup_unlocked(old_key)
        raise File::NotFoundError.new("File not found", file: old_key) unless source
        next rename_directory_unlocked(old_key, new_key) if source.directory?
        raise File::Error.new("Is a directory", file: new_key) if lookup_unlocked(new_key).try(&.directory?)

        # Copied to its old path first and renamed once it is complete, so that
        # a file at the new path is replaced rather than overwritten.
        materialize_unlocked(old_key)
        ensure_parent_dirs_unlocked(new_key)
        @upper.rename(old_key, new_key)
        remove_whiteout_unlocked(new_key)
        @lower_handles.delete(new_key)
        add_whiteout_unlocked(old_key) if entry_in?(@lower, old_key)
      end
    end

    # Makes sure that the visible file or symbolic link *key* is in the upper layer.
    private def materialize_unlocked(key : String) : Nil
      return if entry_in?(@upper, key)
      if @lower.symlink?(key)
        ensure_parent_dirs_unlocked(key)
        @upper.symlink(@lower.readlink(key), key)
      else
        copy_to_upper_unlocked(key)
      end
    end

    # Whether *layer* has an entry at *key*, even if it is a dangling link.
    private def entry_in?(layer : Provider, key : String) : Bool
      !layer.info?(key, follow_symlinks: false).nil?
    end

    private def rename_directory_unlocked(old_key : String, new_key : String) : Nil
      raise File::Error.new("Cannot rename root directory", file: old_key) if old_key == "/"
      if new_key.starts_with?("#{old_key}/")
        raise File::Error.new("Cannot rename directory into itself", file: old_key)
      end

      if existing = lookup_unlocked(new_key)
        raise File::Error.new("Not a directory", file: new_key) unless existing.directory?
        raise File::Error.new("Target directory not empty", file: new_key) unless children_unlocked(new_key).empty?
      end

      ensure_parent_dirs_unlocked(new_key)
      remove_whiteout_unlocked(new_key)

      # If directory only exists in upper and not in lower, delegate directly when possible
      if @upper.directory?(old_key) && !@lower.directory?(old_key)
        @upper.rename(old_key, new_key)
        if @opaque_dirs.delete(old_key)
          invalidate_opaque_cache_unlocked(old_key)
          add_opaque_unlocked(new_key)
        elsif exists_in_lower?(new_key)
          add_opaque_unlocked(new_key)
        end
        return
      end

      # Merged or lower-only directory: materialize visible tree into new_key in upper
      copy_dir_tree_to_upper_unlocked(old_key, new_key)
      if exists_in_lower?(new_key)
        add_opaque_unlocked(new_key)
      end

      # Remove old_key from upper if present
      remove_upper_tree_unlocked(old_key) if @upper.directory?(old_key)

      # Whiteout and mark opaque in lower
      if exists_in_lower?(old_key)
        add_whiteout_unlocked(old_key)
        add_opaque_unlocked(old_key)
      end
    end

    private def copy_dir_tree_to_upper_unlocked(src_dir : String, dst_dir : String) : Nil
      @upper.mkdir_p(dst_dir) unless @upper.directory?(dst_dir)
      children_unlocked(src_dir).each do |name|
        src_child = src_dir == "/" ? "/#{name}" : "#{src_dir}/#{name}"
        dst_child = dst_dir == "/" ? "/#{name}" : "#{dst_dir}/#{name}"

        if lookup_unlocked(src_child).try(&.directory?)
          copy_dir_tree_to_upper_unlocked(src_child, dst_child)
        else
          materialize_unlocked(src_child)
          @upper.rename(src_child, dst_child)
        end
      end
    end

    private def remove_upper_tree_unlocked(dir : String) : Nil
      @upper.children(dir).each do |name|
        child = dir == "/" ? "/#{name}" : "#{dir}/#{name}"
        if @upper.directory?(child) && !@upper.symlink?(child)
          remove_upper_tree_unlocked(child)
        else
          @upper.delete_file(child)
        end
      end
      @upper.rmdir(dir)
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      key = normalize_path(path)
      @lock.write do
        key = resolve_links_unlocked(key)
        raise File::NotFoundError.new("File not found", file: key) unless exists_unlocked?(key)
        copy_to_upper_unlocked(key) unless @upper.exists?(key)
        @upper.chmod(key, permissions)
      end
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      key = normalize_path(path)
      @lock.write do
        key = resolve_links_unlocked(key)
        raise File::NotFoundError.new("File not found", file: key) unless exists_unlocked?(key)
        copy_to_upper_unlocked(key) unless @upper.exists?(key)
        @upper.chown(key, uid, gid)
      end
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      key = normalize_path(path)
      @lock.write do
        key = resolve_links_unlocked(key)
        raise File::NotFoundError.new("File not found", file: key) unless exists_unlocked?(key)
        copy_to_upper_unlocked(key) unless @upper.exists?(key)
        @upper.utime(key, atime, mtime)
      end
    end

    # === LINKS ===

    def link(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      @lock.write do
        raise File::NotFoundError.new("File not found", file: old_key) unless exists_unlocked?(old_key)
        raise File::AlreadyExistsError.new("File exists", file: new_key) if lookup_unlocked(new_key)
        old_key = resolve_links_unlocked(old_key)
        copy_to_upper_unlocked(old_key) unless @upper.exists?(old_key)
        ensure_parent_dirs_unlocked(new_key)
        @upper.link(old_key, new_key)
        remove_whiteout_unlocked(new_key)
      end
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      target_str = old_path.to_s
      raise ArgumentError.new("Path contains null byte") if target_str.includes?('\0')
      new_key = normalize_path(new_path)

      @lock.write do
        raise File::AlreadyExistsError.new("File exists", file: new_key) if lookup_unlocked(new_key)
        ensure_parent_dirs_unlocked(new_key)
        @upper.symlink(target_str, new_key)
        remove_whiteout_unlocked(new_key)
      end
    end

    def readlink(path : Path | String) : String
      key = normalize_path(path)
      @lock.read { readlink_unlocked(key) }
    end

    private def readlink_unlocked(key : String) : String
      begin
        return @upper.readlink(key) if @upper.symlink?(key)
      rescue
      end

      raise File::NotFoundError.new("Not found", file: key) if whited_out_unlocked?(key)

      begin
        return @lower.readlink(key) if @lower.symlink?(key)
      rescue
      end

      raise File::Error.new("Not a symbolic link", file: key)
    end

    # === DIRECTORY OPERATIONS ===

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      key = normalize_path(path)

      @lock.write do
        if @upper.exists?(key)
          raise File::AlreadyExistsError.new("Directory already exists", file: key)
        end

        ensure_parent_dirs_unlocked(key)
        # Clear whiteout so the new directory is visible, but preserve @opaque_dirs
        # so previously deleted lower-layer children are NOT resurrected!
        remove_whiteout_unlocked(key)
        @upper.mkdir(key, mode)
      end
    end

    def rmdir(path : Path | String) : Nil
      key = normalize_path(path)

      @lock.write do
        raise File::NotFoundError.new("Directory not found", file: key) unless directory_unlocked?(key)

        # Check merged children (upper + visible lower), not just upper!
        unless children_unlocked(key).empty?
          raise File::Error.new("Directory not empty", file: key)
        end

        if @upper.directory?(key)
          @upper.rmdir(key)
        end

        if exists_in_lower?(key)
          add_whiteout_unlocked(key)
          add_opaque_unlocked(key)
        end
      end
    end

    def entries(path : Path | String) : Array(String)
      key = normalize_path(path)
      @lock.read { entries_unlocked(key) }
    end

    private def entries_unlocked(key : String) : Array(String)
      raise File::NotFoundError.new("Directory not found", file: key) unless directory_unlocked?(key)

      result = Set(String).new
      result.add(".")
      result.add("..")

      if @upper.directory?(key)
        @upper.entries(key).each do |entry|
          next if entry == "." || entry == ".."
          result.add(entry)
        end
      end

      unless opaque_unlocked?(key)
        if @lower.directory?(key)
          whited_basenames = @whiteouts_by_parent[key]?

          @lower.entries(key).each do |entry|
            next if entry == "." || entry == ".."
            next if whited_basenames && whited_basenames.includes?(entry)
            result.add(entry)
          end
        end
      end

      result.to_a
    end

    private def children_unlocked(key : String) : Array(String)
      entries_unlocked(key).reject { |e| e == "." || e == ".." }
    end

    # Override mkdir_p for better performance
    def mkdir_p(path : Path | String, mode : File::Permissions = File::Permissions.new(0o777)) : Nil
      key = normalize_path(path)

      @lock.write do
        return if @upper.directory?(key)

        paths_to_create = [] of String
        current = Path.new(key)

        while current && current.to_s != "/"
          current_str = current.to_s
          if @upper.directory?(current_str)
            break
          else
            paths_to_create << current_str
          end
          current = current.parent
        end

        paths_to_create.reverse_each do |path_to_create|
          @upper.mkdir(path_to_create, mode)
          # Clear whiteout, preserve opaque marker
          remove_whiteout_unlocked(path_to_create)
        rescue File::AlreadyExistsError
        end
      end
    end

    def temp_directory : String
      @upper.temp_directory
    end

    # === HELPER METHODS ===

    private def normalize_path(path : Path | String) : String
      str = path.to_s
      raise ArgumentError.new("Path contains null byte") if str.includes?('\0')
      p = Path.new(str).normalize.to_s
      p == "" ? "/" : p
    end

    private def exists_unlocked?(key : String) : Bool
      !info_unlocked?(key, true, Set(String).new, 0).nil?
    end

    private def directory_unlocked?(key : String) : Bool
      info_unlocked?(key, true, Set(String).new, 0).try(&.type.directory?) || false
    end

    # Whether the lower layer's entry at *path*, if any, is hidden.
    private def whited_out_unlocked?(path : String) : Bool
      return true if path != "/" && opaque_unlocked?(Path.new(path).dirname)
      cached = @whiteout_cache[path]?
      return cached unless cached.nil?
      compute_whiteout_unlocked(path)
    end

    private def compute_whiteout_unlocked(path : String) : Bool
      return true if @whiteouts.includes?(path)
      return true if @whiteouts.includes?("/")

      parent = Path.new(path).parent
      while parent && parent.to_s != "/"
        parent_str = parent.to_s
        return true if @whiteouts.includes?(parent_str)
        parent = parent.parent
      end

      false
    end

    private def opaque_unlocked?(path : String) : Bool
      cached = @opaque_cache[path]?
      return cached unless cached.nil?
      compute_opaque_unlocked(path)
    end

    private def compute_opaque_unlocked(path : String) : Bool
      return true if @opaque_dirs.includes?(path)
      return true if @opaque_dirs.includes?("/")

      parent = Path.new(path).parent
      while parent && parent.to_s != "/"
        parent_str = parent.to_s
        return true if @opaque_dirs.includes?(parent_str)
        parent = parent.parent
      end

      false
    end

    private def exists_in_lower?(path : String) : Bool
      @lower.exists?(path)
    end

    private def symlink_in_overlay_unlocked?(path : String) : Bool
      return true if @upper.symlink?(path)
      return false if whited_out_unlocked?(path)
      @lower.symlink?(path)
    end

    private def add_whiteout_unlocked(path : String) : Nil
      # Whatever appears at this path later is a different file.
      @lower_handles.delete(path)
      @whiteouts.add(path)
      if path != "/"
        parent = Path.new(path).parent.try(&.to_s) || "/"
        base = Path.new(path).basename
        (@whiteouts_by_parent[parent] ||= Set(String).new).add(base)
      end
      invalidate_whiteout_cache_unlocked(path)
      cache_whiteout_unlocked(path, true)
    end

    private def remove_whiteout_unlocked(path : String) : Bool
      removed = @whiteouts.delete(path)
      if removed && path != "/"
        parent = Path.new(path).parent.try(&.to_s) || "/"
        base = Path.new(path).basename
        if set = @whiteouts_by_parent[parent]?
          set.delete(base)
          @whiteouts_by_parent.delete(parent) if set.empty?
        end
      end
      invalidate_whiteout_cache_unlocked(path) if removed
      removed
    end

    private def add_opaque_unlocked(path : String) : Nil
      @opaque_dirs.add(path)
      invalidate_opaque_cache_unlocked(path)
      cache_opaque_unlocked(path, true)
    end

    private def cache_whiteout_unlocked(path : String, value : Bool) : Nil
      @whiteout_cache.clear if @whiteout_cache.size >= MAX_CACHE_SIZE
      @whiteout_cache[path] = value
    end

    private def cache_opaque_unlocked(path : String, value : Bool) : Nil
      @opaque_cache.clear if @opaque_cache.size >= MAX_CACHE_SIZE
      @opaque_cache[path] = value
    end

    private def invalidate_whiteout_cache_unlocked(path : String) : Nil
      if path == "/"
        @whiteout_cache.clear
      else
        @whiteout_cache.delete(path)
        prefix = "#{path}/"
        @whiteout_cache.reject! { |cached_path, _| cached_path.starts_with?(prefix) }
      end
    end

    private def invalidate_opaque_cache_unlocked(path : String) : Nil
      if path == "/"
        @opaque_cache.clear
      else
        @opaque_cache.delete(path)
        prefix = "#{path}/"
        @opaque_cache.reject! { |cached_path, _| cached_path.starts_with?(prefix) }
      end
    end

    # Copies a file of the lower layer to the same path in the upper layer.
    private def copy_to_upper_unlocked(path : String) : Nil
      raise File::NotFoundError.new("File not found in lower layer", file: path) unless @lower.exists?(path)
      ensure_parent_dirs_unlocked(path)
      begin
        copy_content_unlocked(path)
      rescue ex
        # An incomplete copy would hide the original.
        @upper.delete?(path)
        raise ex
      end
      if info = @lower.info?(path)
        @upper.chmod(path, info.permissions) rescue nil
      end
      move_lower_handles_unlocked(path)
    end

    # Streams the content, so the file is never held in memory as a whole.
    private def copy_content_unlocked(path : String) : Nil
      source = @lower.open(path, "r")
      begin
        target = @upper.open(path, "w")
        begin
          IO.copy(source, target)
        ensure
          target.close
        end
      ensure
        source.close
      end
    end

    private def ensure_parent_dirs_unlocked(path : String) : Nil
      parent = Path.new(path).parent
      return unless parent

      parent_str = parent.to_s
      return if parent_str == "/"
      return if @upper.directory?(parent_str)

      ensure_parent_dirs_unlocked(parent_str)
      @upper.mkdir(parent_str, File::Permissions.new(0o755))
    end

    private def merged_directory_unlocked?(path : String) : Bool
      return false if whited_out_unlocked?(path) || opaque_unlocked?(path)
      @lower.directory?(path)
    end

    # Follows symbolic links at *path* itself across both layers. A link whose
    # target does not exist here is left to the layer it is in.
    private def resolve_links_unlocked(path : String) : String
      resolved = path
      MAX_SYMLINK_DEPTH.times do
        unless symlink_in_overlay_unlocked?(resolved)
          return lookup_unlocked(resolved) ? resolved : path
        end
        resolved = resolve_symlink_unlocked(resolved)
      end
      raise File::Error.new("Too many levels of symbolic links", file: path)
    end

    private def resolve_symlink_unlocked(path : String) : String
      target = readlink_unlocked(path)
      if Path.new(target).absolute?
        normalize_path(target)
      else
        resolved = Path.new(path).parent.try { |parent_path| (parent_path / target).normalize.to_s } || target
        normalize_path(resolved)
      end
    end

    # === METADATA PERSISTENCE (Optional) ===

    private def load_metadata : Nil
      return unless path = @metadata_path
      return unless @upper.exists?(path)

      content = @upper.read(path)
      data = JSON.parse(content)

      @lock.write do
        data["whiteouts"]?.try &.as_a.each do |whiteout|
          add_whiteout_unlocked(normalize_path(whiteout.as_s))
        end

        data["opaque_dirs"]?.try &.as_a.each do |opaque_dir|
          add_opaque_unlocked(normalize_path(opaque_dir.as_s))
        end
      end
    end

    # Persists current whiteout and opaque-directory sets to `#metadata_path`
    # inside `#upper`. No-op if `#metadata_path` is `nil`.
    def save_metadata : Nil
      return unless path = @metadata_path

      json = @lock.read do
        {
          "whiteouts"   => @whiteouts.to_a,
          "opaque_dirs" => @opaque_dirs.to_a,
        }.to_json
      end

      @upper.write(path, json)
    end

    # Marks the directory at `path` as opaque so lower-layer entries beneath it
    # are completely hidden.
    def mark_opaque(path : Path | String) : Nil
      key = normalize_path(path)
      @lock.write do
        add_opaque_unlocked(key)
      end
    end

    # Copies all visible lower-layer directories and files into `#upper` and
    # clears whiteout/opaque tracking state.
    def flatten : Nil
      @lock.write do
        flatten_dir_unlocked("/")
        @whiteouts.clear
        @whiteouts_by_parent.clear
        @opaque_dirs.clear
        @whiteout_cache.clear
        @opaque_cache.clear
      end
      save_metadata if @metadata_path
    end

    private def flatten_dir_unlocked(path : String) : Nil
      return unless @lower.directory?(path)

      @lower.children(path).each do |entry|
        entry_path = path == "/" ? "/#{entry}" : "#{path}/#{entry}"

        next if whited_out_unlocked?(entry_path)

        if @lower.directory?(entry_path)
          @upper.mkdir_p(entry_path) unless @upper.directory?(entry_path)
          flatten_dir_unlocked(entry_path) unless opaque_unlocked?(entry_path)
        elsif @lower.file?(entry_path) && !@upper.exists?(entry_path)
          copy_to_upper_unlocked(entry_path)
        end
      end
    end

    # === CAPABILITY OVERRIDES ===

    def readonly? : Bool
      @upper.readonly?
    end

    def supports_symlinks? : Bool
      @upper.supports_symlinks?
    end

    def supports_hard_links? : Bool
      @upper.supports_hard_links?
    end

    def supports_exclusive_create? : Bool
      @upper.supports_exclusive_create?
    end

    def supports_chmod? : Bool
      @upper.supports_chmod?
    end

    def supports_chown? : Bool
      @upper.supports_chown?
    end

    def supports_locking? : Bool
      @upper.supports_locking?
    end

    def supports_fsync? : Bool
      @upper.supports_fsync?
    end
  end
end
