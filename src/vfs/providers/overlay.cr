require "json"

module VFS
  # OverlayProvider implements a classic overlay/union filesystem where writes go to
  # an upper (writable) layer while reads fall back to a lower (read-only) layer.
  #
  # This is similar to Docker's overlay filesystem and Linux OverlayFS, supporting:
  # - Copy-on-write semantics for modifications
  # - Whiteouts to hide deleted files in the lower layer
  # - Opaque directories that completely mask lower layer contents
  # - Directory entry merging across layers
  #
  # Example:
  # ```
  # upper = VFS::MemoryProvider.new
  # lower = VFS::LocalProvider.new
  # overlay = VFS::OverlayProvider.new(upper, lower)
  # ```
  class OverlayProvider < Provider
    getter upper : Provider
    getter lower : Provider

    # Paths that have been deleted (hides lower layer files)
    @whiteouts : Set(String)

    # Directories that completely hide lower layer contents
    @opaque_dirs : Set(String)

    # Optional path to persist whiteouts/opaque metadata
    property metadata_path : String?

    # Performance caches
    @path_cache : Hash(String, String)
    @whiteout_cache : Hash(String, Bool)
    @opaque_cache : Hash(String, Bool)

    def initialize(@upper : Provider, @lower : Provider, @metadata_path : String? = nil)
      @whiteouts = Set(String).new
      @opaque_dirs = Set(String).new
      @path_cache = {} of String => String
      @whiteout_cache = {} of String => Bool
      @opaque_cache = {} of String => Bool
      load_metadata if @metadata_path
    end

    # === FILE I/O ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_path(path)

      case mode
      when "r", "rb"
        open_readonly(key, mode)
      when "w", "wb"
        open_writeonly(key, mode)
      when "a", "ab"
        open_append(key, mode)
      when "r+", "r+b", "rb+"
        open_readwrite_existing(key, mode)
      when "w+", "w+b", "wb+"
        open_readwrite_truncate(key, mode)
      when "a+", "a+b", "ab+"
        open_readwrite_append(key, mode)
      else
        raise ArgumentError.new("Unknown mode: #{mode}")
      end
    end

    # Open file in read-only mode
    private def open_readonly(key : String, mode : String) : IO
      return @upper.open(key, mode) if @upper.exists?(key)
      raise File::NotFoundError.new("File not found", file: key) if whited_out?(key)
      return @lower.open(key, mode) if @lower.exists?(key)
      raise File::NotFoundError.new("File not found", file: key)
    end

    # Open file in write-only mode (truncate)
    private def open_writeonly(key : String, mode : String) : IO
      prepare_for_write(key)
      @upper.open(key, mode)
    end

    # Open file in append-only mode
    private def open_append(key : String, mode : String) : IO
      prepare_for_write(key)
      ensure_in_upper_for_write(key)
      @upper.open(key, mode)
    end

    # Open existing file in read-write mode
    private def open_readwrite_existing(key : String, mode : String) : IO
      raise File::NotFoundError.new("File not found", file: key) unless exists?(key)
      copy_to_upper(key) unless @upper.exists?(key)
      @upper.open(key, mode)
    end

    # Open file in read-write mode with truncate
    private def open_readwrite_truncate(key : String, mode : String) : IO
      prepare_for_write(key)
      @upper.open(key, mode)
    end

    # Open file in read-write append mode
    private def open_readwrite_append(key : String, mode : String) : IO
      prepare_for_write(key)
      ensure_in_upper_for_write(key)
      @upper.open(key, mode)
    end

    # Prepare directory structure and remove whiteout for write operations
    private def prepare_for_write(key : String) : Nil
      ensure_parent_dirs(key)
      if @whiteouts.delete(key)
        invalidate_whiteout_cache(key)
      end
    end

    # Ensure file exists in upper layer for write operations (copy-on-write)
    private def ensure_in_upper_for_write(key : String) : Nil
      unless @upper.exists?(key)
        copy_to_upper(key) if exists_in_lower?(key)
      end
    end

    # === FILE METADATA ===

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) || raise File::NotFoundError.new("Not found", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      key = normalize_path(path)

      # Handle symlink following
      if follow_symlinks && symlink_in_overlay?(key)
        target = resolve_symlink(key)
        return info?(target, follow_symlinks: true)
      end

      # Check upper first
      if result = @upper.info?(key, follow_symlinks: false)
        return result
      end

      # Check if whited out
      return nil if whited_out?(key)

      # Check lower
      if result = @lower.info?(key, follow_symlinks: false)
        return result
      end

      # Check if this is a "merged" directory (exists in lower but not upper)
      if merged_directory?(key)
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

      raise File::NotFoundError.new("File not found", file: key) unless exists?(key)

      # Delete from upper if present
      @upper.delete_file(key) if @upper.exists?(key)

      # Add whiteout if exists in lower layer
      if exists_in_lower?(key)
        @whiteouts.add(key)
        invalidate_whiteout_cache(key)
      end
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      raise File::NotFoundError.new("File not found", file: old_key) unless exists?(old_key)

      ensure_parent_dirs(new_key)
      if @whiteouts.delete(new_key)
        invalidate_whiteout_cache(new_key)
      end

      if @upper.exists?(old_key)
        # File is in upper - can rename directly within upper
        @upper.rename(old_key, new_key)

        # Add whiteout for old path if it also exists in lower
        if exists_in_lower?(old_key)
          @whiteouts.add(old_key)
          invalidate_whiteout_cache(old_key)
        end
      else
        # File only in lower - copy to upper, then whiteout old path
        copy_to_upper_at(old_key, new_key)
        @whiteouts.add(old_key)
        invalidate_whiteout_cache(old_key)
      end
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      key = normalize_path(path)

      raise File::NotFoundError.new("File not found", file: key) unless exists?(key)

      # Copy-on-write: must modify upper layer
      copy_to_upper(key) unless @upper.exists?(key)
      @upper.chmod(key, permissions)
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      key = normalize_path(path)

      raise File::NotFoundError.new("File not found", file: key) unless exists?(key)

      # Copy-on-write
      copy_to_upper(key) unless @upper.exists?(key)
      @upper.chown(key, uid, gid)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      key = normalize_path(path)

      raise File::NotFoundError.new("File not found", file: key) unless exists?(key)

      # Copy-on-write
      copy_to_upper(key) unless @upper.exists?(key)
      @upper.utime(key, atime, mtime)
    end

    # === LINKS ===

    def link(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      raise File::NotFoundError.new("File not found", file: old_key) unless exists?(old_key)

      # Hard links require both files to be in upper
      copy_to_upper(old_key) unless @upper.exists?(old_key)
      ensure_parent_dirs(new_key)
      if @whiteouts.delete(new_key)
        invalidate_whiteout_cache(new_key)
      end

      @upper.link(old_key, new_key)
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      # Note: old_path is the TARGET (what the symlink points to)
      # new_path is WHERE the symlink is created
      new_key = normalize_path(new_path)

      ensure_parent_dirs(new_key)
      if @whiteouts.delete(new_key)
        invalidate_whiteout_cache(new_key)
      end

      # Create symlink in upper layer
      # old_path is stored as-is (can be relative or absolute)
      @upper.symlink(old_path, new_key)
    end

    def readlink(path : Path | String) : String
      key = normalize_path(path)

      # Check upper first
      begin
        return @upper.readlink(key) if @upper.symlink?(key)
      rescue
        # Not a symlink in upper, continue
      end

      raise File::NotFoundError.new("Not found", file: key) if whited_out?(key)

      # Check lower
      begin
        return @lower.readlink(key) if @lower.symlink?(key)
      rescue
        # Not a symlink in lower
      end

      raise File::Error.new("Not a symbolic link", file: key)
    end

    # === DIRECTORY OPERATIONS ===

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      key = normalize_path(path)

      # Check if directory already exists in upper layer
      # (It's OK if it exists in lower - we'll shadow it)
      if @upper.exists?(key)
        raise File::AlreadyExistsError.new("Directory already exists", file: key)
      end

      ensure_parent_dirs(key)
      if @whiteouts.delete(key)
        invalidate_whiteout_cache(key)
      end
      if @opaque_dirs.delete(key)
        invalidate_opaque_cache(key)
      end

      @upper.mkdir(key, mode)
    end

    def rmdir(path : Path | String) : Nil
      key = normalize_path(path)

      raise File::NotFoundError.new("Directory not found", file: key) unless directory?(key)

      # If directory exists in upper, it must be empty in upper to remove
      if @upper.directory?(key)
        upper_children = begin
          @upper.entries(key).reject { |entry| entry == "." || entry == ".." }
        rescue
          [] of String
        end

        unless upper_children.empty?
          raise File::Error.new("Directory not empty", file: key)
        end

        @upper.rmdir(key)
      end

      # If directory also exists in lower, add whiteout and opaque marker
      if exists_in_lower?(key)
        @whiteouts.add(key)
        @opaque_dirs.add(key)
        invalidate_whiteout_cache(key)
        invalidate_opaque_cache(key)
      end
    end

    def entries(path : Path | String) : Array(String)
      key = normalize_path(path)

      raise File::NotFoundError.new("Directory not found", file: key) unless directory?(key)

      result = Set(String).new
      result.add(".")
      result.add("..")

      # Add entries from upper layer
      if @upper.directory?(key)
        @upper.entries(key).each do |entry|
          next if entry == "." || entry == ".."
          result.add(entry)
        end
      end

      # Add entries from lower layer (unless opaque)
      unless opaque?(key)
        if @lower.directory?(key)
          # Optimization: Pre-compute set of whited-out basenames in this directory
          # to avoid building full paths for every entry
          whited_basenames = compute_whited_basenames(key)

          @lower.entries(key).each do |entry|
            next if entry == "." || entry == ".."

            # Fast basename check instead of building full path
            next if whited_basenames.includes?(entry)

            # Skip if already in result (upper takes precedence)
            result.add(entry)
          end
        end
      end

      result.to_a
    end

    # Override mkdir_p for better performance
    def mkdir_p(path : Path | String, mode : File::Permissions = File::Permissions.new(0o777)) : Nil
      key = normalize_path(path)

      # Quick check: if it already exists in upper, we're done
      return if @upper.directory?(key)

      # Collect all parent paths that need to be created
      paths_to_create = [] of String
      current = Path.new(key)

      while current && current.to_s != "/"
        current_str = current.to_s
        # Check if this level exists in upper layer (skip expensive overlay checks)
        if @upper.directory?(current_str)
          break # Found an existing parent, stop here
        else
          paths_to_create << current_str
        end
        current = current.parent
      end

      # Create directories bottom-up (parent first)
      paths_to_create.reverse_each do |path_to_create|
        begin
          @upper.mkdir(path_to_create, mode)
          # Clear whiteout if it existed
          if @whiteouts.delete(path_to_create)
            invalidate_whiteout_cache(path_to_create)
          end
          if @opaque_dirs.delete(path_to_create)
            invalidate_opaque_cache(path_to_create)
          end
        rescue File::AlreadyExistsError
          # Race condition or concurrent creation, that's fine
        end
      end
    end

    def temp_directory : String
      # Use upper layer's temp directory for consistency
      @upper.temp_directory
    end

    # === HELPER METHODS ===

    private def normalize_path(path : Path | String) : String
      path_str = path.to_s
      @path_cache[path_str] ||= begin
        p = Path.new(path).normalize.to_s
        p == "" ? "/" : p
      end
    end

    private def whited_out?(path : String) : Bool
      # Check cache first
      if cached = @whiteout_cache[path]?
        return cached
      end

      result = compute_whiteout(path)
      @whiteout_cache[path] = result
      result
    end

    private def compute_whiteout(path : String) : Bool
      return true if @whiteouts.includes?(path)

      # Check if any parent directory is whited out
      parent = Path.new(path).parent
      while parent && parent.to_s != "/"
        parent_str = parent.to_s
        if @whiteouts.includes?(parent_str)
          return true
        end
        parent = parent.parent
      end

      false
    end

    private def opaque?(path : String) : Bool
      # Check cache first
      if cached = @opaque_cache[path]?
        return cached
      end

      result = compute_opaque(path)
      @opaque_cache[path] = result
      result
    end

    private def compute_opaque(path : String) : Bool
      return true if @opaque_dirs.includes?(path)

      # Check if any parent is opaque
      parent = Path.new(path).parent
      while parent && parent.to_s != "/"
        parent_str = parent.to_s
        if @opaque_dirs.includes?(parent_str)
          return true
        end
        parent = parent.parent
      end

      false
    end

    private def exists_in_lower?(path : String) : Bool
      @lower.exists?(path)
    end

    private def symlink_in_overlay?(path : String) : Bool
      return true if @upper.symlink?(path)
      return false if whited_out?(path)
      @lower.symlink?(path)
    end

    private def invalidate_whiteout_cache(path : String) : Nil
      # Invalidate cache for this path and all descendants
      @whiteout_cache.delete(path)
      # Also clear cache entries that might be affected by this change
      # (descendants that might inherit this path's whiteout status)
      @whiteout_cache.reject! do |cached_path, _|
        cached_path.starts_with?("#{path}/")
      end
    end

    private def invalidate_opaque_cache(path : String) : Nil
      # Invalidate cache for this path and all descendants
      @opaque_cache.delete(path)
      # Also clear cache entries that might be affected by this change
      @opaque_cache.reject! do |cached_path, _|
        cached_path.starts_with?("#{path}/")
      end
    end

    private def compute_whited_basenames(dir_path : String) : Set(String)
      # Get set of basenames that are whited out in this specific directory
      basenames = Set(String).new

      # Check all whiteouts to find ones in this directory
      @whiteouts.each do |whited_path|
        # Quick check: does this whiteout belong to this directory?
        if whited_path.starts_with?(dir_path)
          # Extract basename
          remainder = whited_path[dir_path.size..]
          # Make sure it's a direct child (not a subdirectory file)
          if remainder.starts_with?("/")
            basename = remainder[1..].split('/', 2).first?
            basenames.add(basename) if basename
          end
        end
      end

      basenames
    end

    private def copy_to_upper(path : String) : Nil
      copy_to_upper_at(path, path)
    end

    private def copy_to_upper_at(src_path : String, dest_path : String) : Nil
      # Find source in lower
      if @lower.exists?(src_path)
        ensure_parent_dirs(dest_path)

        # Copy file to upper (uses Provider#copy default implementation)
        content = @lower.read(src_path)
        @upper.write(dest_path, content)

        # Copy permissions and timestamps if available
        if info = @lower.info?(src_path)
          @upper.chmod(dest_path, info.permissions) rescue nil
        end
        return
      end

      raise File::NotFoundError.new("File not found in lower layer", file: src_path)
    end

    private def ensure_parent_dirs(path : String) : Nil
      parent = Path.new(path).parent
      return unless parent

      parent_str = parent.to_s
      return if parent_str == "/"
      return if @upper.directory?(parent_str)

      ensure_parent_dirs(parent_str)
      @upper.mkdir(parent_str, File::Permissions.new(0o755))
    end

    private def merged_directory?(path : String) : Bool
      return false if whited_out?(path) || opaque?(path)
      @lower.directory?(path)
    end

    # Resolve symlink through overlay logic
    private def resolve_symlink(path : String) : String
      target = readlink(path)
      if Path.new(target).absolute?
        target
      else
        Path.new(path).parent.try { |parent_path| (parent_path / target).normalize.to_s } || target
      end
    end

    # === METADATA PERSISTENCE (Optional) ===

    private def load_metadata : Nil
      return unless path = @metadata_path
      return unless @upper.exists?(path)

      content = @upper.read(path)
      data = JSON.parse(content)

      data["whiteouts"]?.try &.as_a.each do |whiteout|
        @whiteouts.add(whiteout.as_s)
      end

      data["opaque_dirs"]?.try &.as_a.each do |opaque_dir|
        @opaque_dirs.add(opaque_dir.as_s)
      end
    end

    def save_metadata : Nil
      return unless path = @metadata_path

      data = {
        "whiteouts"   => @whiteouts.to_a,
        "opaque_dirs" => @opaque_dirs.to_a,
      }

      @upper.write(path, data.to_json)
    end

    # Mark directory as opaque (completely hides lower layer contents)
    def mark_opaque(path : Path | String) : Nil
      key = normalize_path(path)
      @opaque_dirs.add(key)
    end

    # Flatten all layers into upper (optional utility method)
    def flatten : Nil
      flatten_dir("/")
      @whiteouts.clear
      @opaque_dirs.clear
      save_metadata if @metadata_path
    end

    private def flatten_dir(path : String) : Nil
      return unless @lower.directory?(path)

      @lower.children(path).each do |entry|
        entry_path = path == "/" ? "/#{entry}" : "#{path}/#{entry}"

        next if whited_out?(entry_path)

        if @lower.directory?(entry_path)
          @upper.mkdir_p(entry_path) unless @upper.directory?(entry_path)
          flatten_dir(entry_path) unless opaque?(entry_path)
        elsif @lower.file?(entry_path) && !@upper.exists?(entry_path)
          copy_to_upper(entry_path)
        end
      end
    end

    # === CAPABILITY OVERRIDES ===
    # OverlayProvider delegates capabilities to upper provider
    # All operations write to upper, so capabilities depend on upper's support

    def readonly? : Bool
      @upper.readonly?
    end

    def supports_symlinks? : Bool
      @upper.supports_symlinks?
    end

    def supports_hard_links? : Bool
      @upper.supports_hard_links?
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
