require "compress/zip"

module VFS
  # Provider for reading from and writing to ZIP archives.
  # Supports both read-only and read-write modes.
  class ZipProvider < Provider
    @io : IO
    @zip : Compress::Zip::File
    @entries : Hash(String, Compress::Zip::File::Entry)
    @dirs : Set(String)
    @readonly : Bool
    @auto_flush : Bool
    @modified : Bool = false

    # Pending changes for write operations
    @pending_files : Hash(String, Bytes) = {} of String => Bytes
    @pending_dirs : Set(String) = Set(String).new
    @deleted_files : Set(String) = Set(String).new
    @deleted_dirs : Set(String) = Set(String).new
    @pending_times : Hash(String, Time) = {} of String => Time

    def initialize(@io : IO, @readonly : Bool = false, *, @auto_flush : Bool = false)
      @zip = Compress::Zip::File.new(@io)
      @entries = {} of String => Compress::Zip::File::Entry
      @dirs = Set(String).new
      build_index!
    end

    # Build index of all entries and directories
    private def build_index!
      @dirs.add("/")

      @zip.entries.each do |entry|
        # Normalize path to start with /
        path = "/" + entry.filename.lstrip('/')

        if entry.dir?
          # Directory entry
          @dirs.add(path.chomp('/'))
          add_parent_dirs(path)
        else
          # File entry
          @entries[path] = entry
          add_parent_dirs(File.dirname(path))
        end
      end
    end

    # Add all parent directories to the dirs set
    private def add_parent_dirs(path : String)
      parts = path.split('/').reject(&.empty?)
      current = ""

      parts.each do |part|
        current += "/#{part}"
        @dirs.add(current)
      end

      @dirs.add("/") # Ensure root exists
    end

    # Normalize path (ensure leading slash)
    private def normalize_path(path : Path | String) : String
      p = Path.new(path).normalize.to_s
      p = "/" + p unless p.starts_with?('/')
      p == "" ? "/" : p
    end

    # Check if mode is a write mode
    private def write_mode?(mode : String) : Bool
      mode.includes?('w') || mode.includes?('a') || mode.includes?('+')
    end

    # Store pending file change (called by WritableIO)
    protected def store_pending_file(path : String, content : Bytes)
      @pending_files[path] = content
      @modified = true
    end

    # Whether to flush automatically after mutations.
    def auto_flush? : Bool
      @auto_flush
    end

    # IO wrapper that captures writes and stores them in pending changes
    private class WritableIO < IO
      @buffer : IO::Memory
      @provider : ZipProvider
      @path : String
      @closed : Bool = false

      def initialize(@provider : ZipProvider, @path : String, existing_content : Bytes? = nil, append_mode : Bool = false)
        @buffer = IO::Memory.new
        if content = existing_content
          @buffer.write(content)
          if append_mode
            # For append mode, keep position at end
          else
            # For r+ mode, rewind to start so reads work
            @buffer.rewind
          end
        end
      end

      def read(slice : Bytes) : Int32
        @buffer.read(slice)
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("Closed stream") if @closed
        @buffer.write(slice)
      end

      def close : Nil
        return if @closed
        @closed = true
        @provider.store_pending_file(@path, @buffer.to_slice.dup)
        @provider.flush if @provider.auto_flush?
      end

      def closed? : Bool
        @closed
      end
    end

    # === ESSENTIAL PRIMITIVES ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_path(path)

      if write_mode?(mode)
        raise VFS::ReadOnlyError.new("write", key) if @readonly

        # Ensure parent directory exists
        parent = File.dirname(key)
        unless @dirs.includes?(parent) || @pending_dirs.includes?(parent)
          raise File::NotFoundError.new("Parent directory not found", file: parent)
        end

        existing_content : Bytes? = nil
        append_mode = mode.includes?('a')

        # For append mode or r+ mode, get existing content
        # w+ mode should truncate (not load existing content)
        if append_mode || (mode.includes?('+') && !mode.includes?('w'))
          # Check pending files first
          if content = @pending_files[key]?
            existing_content = content
          elsif entry = @entries[key]?
            # Read from zip entry
            io = IO::Memory.new
            entry.open { |e| IO.copy(e, io) }
            existing_content = io.to_slice.dup
          elsif mode.includes?('r')
            # r+ mode requires file to exist
            raise File::NotFoundError.new("File not found", file: key)
          end
        end

        # Return writable IO
        return WritableIO.new(self, key, existing_content, append_mode)
      end

      # Read mode
      # Check pending files first
      if content = @pending_files[key]?
        io = IO::Memory.new(content)
        io.rewind
        return io
      end

      entry = @entries[key]?
      raise File::NotFoundError.new("File not found", file: key) unless entry

      # Copy entry content to IO::Memory for reading
      io = IO::Memory.new
      entry.open { |e| IO.copy(e, io) }
      io.rewind
      io
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) || raise File::NotFoundError.new("File not found", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      key = normalize_path(path)

      # Check if deleted
      return nil if @deleted_files.includes?(key) || @deleted_dirs.includes?(key)

      # Check pending files first
      if content = @pending_files[key]?
        return VFS::FileInfo.new(
          type: File::Type::File,
          permissions: File::Permissions.new(0o644),
          size: content.size.to_i64,
          modification_time: @pending_times[key]? || Time.utc,
          flags: File::Flags::None,
          owner_id: "0",
          group_id: "0",
          path: key
        )
      end

      # Check if it's a file
      if entry = @entries[key]?
        return VFS::FileInfo.new(
          type: File::Type::File,
          permissions: File::Permissions.new(0o644),
          size: entry.uncompressed_size.to_i64,
          modification_time: @pending_times[key]? || entry.time,
          flags: File::Flags::None,
          owner_id: "0",
          group_id: "0",
          path: key
        )
      end

      # Check if it's a directory (including pending)
      if @dirs.includes?(key) || @dirs.includes?(key.chomp('/')) || @pending_dirs.includes?(key)
        return VFS::FileInfo.new(
          type: File::Type::Directory,
          permissions: File::Permissions.new(0o755),
          size: 0_i64,
          modification_time: @pending_times[key]? || Time.utc,
          flags: File::Flags::None,
          owner_id: "0",
          group_id: "0",
          path: key
        )
      end

      nil
    end

    def delete_file(path : Path | String) : Nil
      raise VFS::ReadOnlyError.new("delete", path.to_s) if @readonly
      key = normalize_path(path)

      # Check if file exists
      unless @entries.has_key?(key) || @pending_files.has_key?(key)
        raise File::NotFoundError.new("File not found", file: key)
      end

      # Mark as deleted
      @deleted_files.add(key)
      @pending_files.delete(key)
      @modified = true
      flush if @auto_flush
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      raise VFS::ReadOnlyError.new("rename", old_path.to_s) if @readonly
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)

      # Get file content from old path
      content = if pending = @pending_files[old_key]?
                  pending
                elsif entry = @entries[old_key]?
                  io = IO::Memory.new
                  entry.open { |e| IO.copy(e, io) }
                  io.to_slice.dup
                else
                  raise File::NotFoundError.new("File not found", file: old_key)
                end

      # Move to new path
      @pending_files[new_key] = content
      @deleted_files.add(old_key)
      @pending_files.delete(old_key)

      # Copy modification time if it exists
      if time = @pending_times[old_key]?
        @pending_times[new_key] = time
        @pending_times.delete(old_key)
      end

      @modified = true
      flush if @auto_flush
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      # ZIP files don't support chmod
      raise NotImplementedError.new("ZIP files do not support chmod")
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      # ZIP files don't support chown
      raise NotImplementedError.new("ZIP files do not support chown")
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      raise VFS::ReadOnlyError.new("utime", path.to_s) if @readonly
      key = normalize_path(path)

      # Verify file exists
      unless @entries.has_key?(key) || @pending_files.has_key?(key) || @dirs.includes?(key) || @pending_dirs.includes?(key)
        raise File::NotFoundError.new("File not found", file: key)
      end

      # Store modification time
      @pending_times[key] = mtime
      @modified = true
      flush if @auto_flush
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      # ZIP files don't support hard links
      raise NotImplementedError.new("ZIP files do not support hard links")
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      # ZIP files don't support symbolic links
      raise NotImplementedError.new("ZIP files do not support symbolic links")
    end

    def readlink(path : Path | String) : String
      # ZIP files don't support symbolic links
      raise NotImplementedError.new("ZIP files do not support symbolic links")
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      raise VFS::ReadOnlyError.new("mkdir", path.to_s) if @readonly
      key = normalize_path(path).chomp('/')

      # Check if already exists
      if @dirs.includes?(key) || @pending_dirs.includes?(key)
        raise File::AlreadyExistsError.new("Directory already exists", file: key)
      end

      # Check if parent exists
      parent = File.dirname(key)
      unless parent == "/" || @dirs.includes?(parent) || @pending_dirs.includes?(parent)
        raise File::NotFoundError.new("Parent directory not found", file: parent)
      end

      @pending_dirs.add(key)
      @modified = true
      flush if @auto_flush
    end

    def rmdir(path : Path | String) : Nil
      raise VFS::ReadOnlyError.new("rmdir", path.to_s) if @readonly
      key = normalize_path(path).chomp('/')

      # Check if directory exists
      unless @dirs.includes?(key) || @pending_dirs.includes?(key)
        raise File::NotFoundError.new("Directory not found", file: key)
      end

      # Check if directory is empty (no children in entries or pending files)
      prefix = "#{key}/"
      @entries.each_key do |entry_path|
        if entry_path.starts_with?(prefix) && !@deleted_files.includes?(entry_path)
          raise IO::Error.new("Directory not empty: #{key}")
        end
      end

      @pending_files.each_key do |file_path|
        if file_path.starts_with?(prefix)
          raise IO::Error.new("Directory not empty: #{key}")
        end
      end

      @dirs.each do |dir_path|
        if dir_path != key && dir_path.starts_with?(prefix) && !@deleted_dirs.includes?(dir_path)
          raise IO::Error.new("Directory not empty: #{key}")
        end
      end

      @pending_dirs.each do |dir_path|
        if dir_path != key && dir_path.starts_with?(prefix)
          raise IO::Error.new("Directory not empty: #{key}")
        end
      end

      # Mark as deleted
      @deleted_dirs.add(key)
      @pending_dirs.delete(key)
      @modified = true
      flush if @auto_flush
    end

    def entries(path : Path | String) : Array(String)
      key = normalize_path(path)
      key = key.chomp('/') unless key == "/"

      unless @dirs.includes?(key) || @pending_dirs.includes?(key)
        raise File::NotFoundError.new("Directory not found", file: path.to_s)
      end

      result = [] of String
      result << "."
      result << ".."

      # Find all direct children
      prefix = key == "/" ? "/" : "#{key}/"

      # Add file children from zip
      @entries.each_key do |entry_path|
        next if @deleted_files.includes?(entry_path)
        if entry_path.starts_with?(prefix)
          rest = entry_path[prefix.size..-1]
          name = rest.split('/').first?
          result << name if name && !result.includes?(name)
        end
      end

      # Add pending file children
      @pending_files.each_key do |file_path|
        if file_path.starts_with?(prefix)
          rest = file_path[prefix.size..-1]
          name = rest.split('/').first?
          result << name if name && !result.includes?(name)
        end
      end

      # Add directory children from zip
      @dirs.each do |dir_path|
        next if dir_path == key
        next if @deleted_dirs.includes?(dir_path)
        if dir_path.starts_with?(prefix)
          rest = dir_path[prefix.size..-1]
          name = rest.split('/').first?
          result << name if name && !result.includes?(name)
        end
      end

      # Add pending directory children
      @pending_dirs.each do |dir_path|
        next if dir_path == key
        if dir_path.starts_with?(prefix)
          rest = dir_path[prefix.size..-1]
          name = rest.split('/').first?
          result << name if name && !result.includes?(name)
        end
      end

      result
    end

    def temp_directory : String
      # ZIP files don't have a temp directory concept
      raise NotImplementedError.new("ZIP files do not support temp directories")
    end

    # Override to indicate ZIP files don't support permissions
    def supports_permissions? : Bool
      false
    end

    # Override to indicate ZIP files don't support temp directories
    def supports_temp_directory? : Bool
      false
    end

    # Flush pending changes to the zip file
    def flush : Nil
      return unless @modified
      return if @readonly

      # Build new zip in memory
      new_zip_io = IO::Memory.new

      Compress::Zip::Writer.open(new_zip_io) do |zip|
        # Add existing entries (except deleted ones)
        @entries.each do |path, entry|
          next if @deleted_files.includes?(path)
          next if @pending_files.has_key?(path) # Will be added from pending

          # Copy existing entry
          filename = path.lstrip('/')
          io = IO::Memory.new
          entry.open { |e| IO.copy(e, io) }
          io.rewind

          zip.add(filename, io)
        end

        # Add pending files
        @pending_files.each do |path, content|
          filename = path.lstrip('/')
          io = IO::Memory.new(content)
          zip.add(filename, io)
        end

        # Add pending directories (as empty entries with trailing slash)
        @pending_dirs.each do |path|
          next if @deleted_dirs.includes?(path)
          filename = path.lstrip('/') + "/"
          zip.add_dir(filename)
        end

        # Add existing directories that aren't deleted
        @dirs.each do |path|
          next if path == "/"
          next if @deleted_dirs.includes?(path)
          next if @pending_dirs.includes?(path) # Will be added from pending
          filename = path.lstrip('/') + "/"
          zip.add_dir(filename)
        end
      end

      # Replace original IO content with new zip
      new_zip_io.rewind

      # Seek to start and truncate if possible
      if io = @io.as?(::File)
        io.rewind
        io.truncate(0)
      elsif @io.responds_to?(:rewind)
        @io.rewind
      end

      IO.copy(new_zip_io, @io)

      # Rebuild index from new zip
      @io.rewind if @io.responds_to?(:rewind)
      @zip = Compress::Zip::File.new(@io)
      @entries.clear
      @dirs.clear
      build_index!

      # Clear pending changes
      @pending_files.clear
      @pending_dirs.clear
      @deleted_files.clear
      @deleted_dirs.clear
      @pending_times.clear
      @modified = false
    end

    # === CAPABILITY OVERRIDES ===
    # ZipProvider doesn't support symlinks, hard links, or file locking
    # chmod/chown raise NotImplementedError
    # readonly status depends on constructor parameter

    def readonly? : Bool
      @readonly
    end

    def supports_permissions? : Bool
      false
    end

    # Auto-flush on finalization
    def finalize
      flush if @modified && !@readonly
    rescue
      # Suppress errors during finalization to avoid crashes
    end
  end
end
