require "compress/zip"
require "random/secure"
require "sync/rw_lock"
require "../open_mode"

module VFS
  # Concurrency-safe provider for reading from and writing to ZIP archives.
  #
  # Supports both read-only and read-write modes, optional `auto_flush`,
  # atomic temp-file replacement on `#flush` when backed by a `::File`, and
  # Zip-Slip / Zip-Bomb protection via `max_file_size` and `max_total_bytes`.
  #
  # Files are held as a whole while they are open: a handle sees the content the
  # file had when it was opened, and stores its own when flushed or closed.
  #
  # ```
  # vfs = VFS.zip("archive.zip", max_file_size: 10_485_760_i64)
  # vfs.file.write("/hello.txt", "world")
  # vfs.provider.as(VFS::ZipProvider).flush
  # ```
  class ZipProvider < Provider
    # Maximum allowed uncompressed size in bytes per entry, or `nil` if unlimited.
    getter max_file_size : Int64?

    # Maximum allowed total uncompressed bytes across the archive, or `nil` if unlimited.
    getter max_total_bytes : Int64?

    @lock : Sync::RWLock
    @io : IO
    @zip : Compress::Zip::File
    @entries : Hash(String, Compress::Zip::File::Entry)
    @dirs : Set(String)
    @readonly : Bool
    @auto_flush : Bool
    @modified : Bool = false
    @closed : Atomic(Bool)

    # Pending changes for write operations
    @pending_files : Hash(String, Bytes) = {} of String => Bytes
    @pending_dirs : Set(String) = Set(String).new
    @deleted_files : Set(String) = Set(String).new
    @deleted_dirs : Set(String) = Set(String).new
    @pending_times : Hash(String, Time) = {} of String => Time

    # Creates a `ZipProvider` backed by seekable `io`.
    #
    # Rejects entries containing null bytes or `..` path traversal segments
    # (Zip-Slip) and enforces optional `max_file_size` / `max_total_bytes`
    # decompression quotas (Zip-Bomb protection).
    def initialize(
      @io : IO,
      @readonly : Bool = false,
      *,
      @auto_flush : Bool = false,
      @max_file_size : Int64? = nil,
      @max_total_bytes : Int64? = nil,
    )
      @lock = Sync::RWLock.new
      @closed = Atomic(Bool).new(false)
      @zip = Compress::Zip::File.new(@io)
      @entries = {} of String => Compress::Zip::File::Entry
      @dirs = Set(String).new
      build_index!
    end

    # Build index of all entries and directories (with Zip-Slip and Zip-Bomb checks)
    private def build_index!
      @dirs.add("/")
      total_uncompressed = 0_i64

      @zip.entries.each do |entry|
        raw = entry.filename
        if raw.includes?('\0')
          raise ArgumentError.new("Zip entry contains null byte: #{raw}")
        end

        # Zip-Slip protection: reject any ".." traversal segment (POSIX or Windows separators)
        raw.split(/[\/\\]/).each do |seg|
          if seg == ".."
            raise File::AccessDeniedError.new("Zip entry contains path traversal: #{raw}", file: raw)
          end
        end

        path = "/" + raw.lstrip('/')

        if entry.dir?
          @dirs.add(path.chomp('/'))
          add_parent_dirs(path)
        else
          size = entry.uncompressed_size.to_i64
          if (max_f = @max_file_size) && size > max_f
            raise IO::Error.new("Zip entry '#{raw}' exceeds max_file_size (#{max_f} bytes)")
          end
          total_uncompressed += size
          if (max_t = @max_total_bytes) && total_uncompressed > max_t
            raise IO::Error.new("Zip archive exceeds max_total_bytes (#{max_t} bytes)")
          end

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

      @dirs.add("/")
    end

    # Normalize path (ensure leading slash and reject null bytes)
    private def normalize_path(path : Path | String) : String
      str = path.to_s
      raise ArgumentError.new("Path contains null byte") if str.includes?('\0')
      p = Path.new(str).normalize.to_s
      p = "/" + p unless p.starts_with?('/')
      p == "" ? "/" : p
    end

    private def dir_exists_unlocked?(key : String) : Bool
      return true if key == "/"
      return false if @deleted_dirs.includes?(key)
      @pending_dirs.includes?(key) || @dirs.includes?(key)
    end

    private def file_exists_unlocked?(key : String) : Bool
      return false if @deleted_files.includes?(key)
      @pending_files.has_key?(key) || @entries.has_key?(key)
    end

    private def read_entry_bounded_unlocked(entry : Compress::Zip::File::Entry) : Bytes
      io = IO::Memory.new
      entry.open do |e|
        copy_bounded(e, io, @max_file_size)
      end
      io.to_slice.dup
    end

    private def copy_bounded(src : IO, dst : IO, limit : Int64?) : Int64
      buf = Bytes.new(8192)
      total = 0_i64
      loop do
        n = src.read(buf)
        break if n == 0
        total += n
        if limit && total > limit
          raise IO::Error.new("Zip decompression exceeded max_file_size (#{limit} bytes)")
        end
        dst.write(buf[0, n])
      end
      total
    end

    # :nodoc:
    protected def store_pending_file(path : String, content : Bytes)
      if (max_f = @max_file_size) && content.size.to_i64 > max_f
        raise IO::Error.from_os_error("File size quota exceeded (max #{max_f} bytes)", Errno::EFBIG)
      end

      should_flush = false
      @lock.write do
        if max_t = @max_total_bytes
          total = content.size.to_i64
          @pending_files.each do |k, v|
            total += v.size.to_i64 unless k == path
          end
          @entries.each do |k, e|
            next if k == path || @deleted_files.includes?(k) || @pending_files.has_key?(k)
            total += e.uncompressed_size.to_i64
          end
          if total > max_t
            raise IO::Error.from_os_error("Zip total size quota exceeded (max #{max_t} bytes)", Errno::ENOSPC)
          end
        end

        @deleted_files.delete(path)
        @pending_files[path] = content
        @modified = true
        should_flush = @auto_flush
      end

      flush if should_flush
    end

    # Whether to flush automatically after mutations.
    def auto_flush? : Bool
      @auto_flush
    end

    # IO wrapper that captures writes and stores them in pending changes
    private class WritableIO < IO
      getter path : String

      @buffer : IO::Memory
      @provider : ZipProvider
      @closed : Atomic(Bool)

      def initialize(@provider : ZipProvider, @path : String, existing_content : Bytes? = nil, append_mode : Bool = false)
        @closed = Atomic(Bool).new(false)
        @buffer = IO::Memory.new
        if content = existing_content
          @buffer.write(content)
          unless append_mode
            @buffer.rewind
          end
        end
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.read(slice)
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("Closed stream") if @closed.get
        if max_f = @provider.max_file_size
          projected = Math.max(@buffer.size.to_i64, @buffer.pos.to_i64 + slice.size.to_i64)
          if projected > max_f
            raise IO::Error.from_os_error("File size quota exceeded (max #{max_f} bytes)", Errno::EFBIG)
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

      def flush : Nil
        raise IO::Error.new("Closed stream") if @closed.get
        @buffer.flush
        @provider.store_pending_file(@path, @buffer.to_slice.dup)
      end

      def close : Nil
        return if @closed.swap(true)
        @provider.store_pending_file(@path, @buffer.to_slice.dup)
      end

      def closed? : Bool
        @closed.get
      end
    end

    # === ESSENTIAL PRIMITIVES ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_path(path)

      parsed = OpenMode.parse(mode)
      if parsed.write?
        raise VFS::ReadOnlyError.new("write", key) if @readonly

        # Serialize @io reads under write lock to protect seek cursor
        existing_content : Bytes? = nil
        append_mode = parsed.append?

        @lock.write do
          parent = File.dirname(key)
          unless dir_exists_unlocked?(parent)
            raise File::NotFoundError.new("Parent directory not found", file: parent)
          end

          if parsed.exclusive?
            if file_exists_unlocked?(key) || dir_exists_unlocked?(key)
              raise File::AlreadyExistsError.new("File exists", file: key)
            end
            # Takes the name now, before the handle stores any content.
            @deleted_files.delete(key)
            @pending_files[key] = Bytes.empty
            @modified = true
          elsif !parsed.truncate?
            if !@deleted_files.includes?(key) && (content = @pending_files[key]?)
              existing_content = content.dup
            elsif !@deleted_files.includes?(key) && (entry = @entries[key]?)
              existing_content = read_entry_bounded_unlocked(entry)
            elsif !parsed.create?
              raise File::NotFoundError.new("File not found", file: key)
            end
          end
        end

        return WritableIO.new(self, key, existing_content, append_mode)
      end

      # Read mode: check pending first under read lock, fall back to serialized @io read under write lock
      pending = @lock.read do
        raise File::NotFoundError.new("File not found", file: key) if @deleted_files.includes?(key)
        @pending_files[key]?.try(&.dup)
      end

      if pending
        return IO::Memory.new(pending, writable: false)
      end

      bytes = @lock.write do
        raise File::NotFoundError.new("File not found", file: key) if @deleted_files.includes?(key)
        if content = @pending_files[key]?
          content.dup
        elsif entry = @entries[key]?
          read_entry_bounded_unlocked(entry)
        else
          raise File::NotFoundError.new("File not found", file: key)
        end
      end

      IO::Memory.new(bytes, writable: false)
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) || raise File::NotFoundError.new("File not found", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      key = normalize_path(path)

      @lock.read do
        return if @deleted_files.includes?(key) || @deleted_dirs.includes?(key)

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

        dir_key = key == "/" ? "/" : key.chomp('/')
        if dir_exists_unlocked?(dir_key)
          return VFS::FileInfo.new(
            type: File::Type::Directory,
            permissions: File::Permissions.new(0o755),
            size: 0_i64,
            modification_time: @pending_times[dir_key]? || Time.utc,
            flags: File::Flags::None,
            owner_id: "0",
            group_id: "0",
            path: key
          )
        end

        nil
      end
    end

    def delete_file(path : Path | String) : Nil
      raise VFS::ReadOnlyError.new("delete", path.to_s) if @readonly
      key = normalize_path(path)

      should_flush = false
      @lock.write do
        unless file_exists_unlocked?(key)
          raise File::NotFoundError.new("File not found", file: key)
        end

        @deleted_files.add(key)
        @pending_files.delete(key)
        @pending_times.delete(key)
        @modified = true
        should_flush = @auto_flush
      end

      flush if should_flush
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      raise VFS::ReadOnlyError.new("rename", old_path.to_s) if @readonly
      old_key = normalize_path(old_path)
      new_key = normalize_path(new_path)
      return if old_key == new_key

      should_flush = false
      @lock.write do
        if @deleted_files.includes?(old_key)
          raise File::NotFoundError.new("File not found", file: old_key)
        end

        content = if pending = @pending_files[old_key]?
                    pending
                  elsif entry = @entries[old_key]?
                    read_entry_bounded_unlocked(entry)
                  else
                    raise File::NotFoundError.new("File not found", file: old_key)
                  end

        @deleted_files.delete(new_key)
        @pending_files[new_key] = content
        @deleted_files.add(old_key)
        @pending_files.delete(old_key)

        if time = @pending_times.delete(old_key)
          @pending_times[new_key] = time
        end

        @modified = true
        should_flush = @auto_flush
      end

      flush if should_flush
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      raise NotImplementedError.new("ZIP files do not support chmod")
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      raise NotImplementedError.new("ZIP files do not support chown")
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      raise VFS::ReadOnlyError.new("utime", path.to_s) if @readonly
      key = normalize_path(path)

      should_flush = false
      @lock.write do
        unless file_exists_unlocked?(key) || dir_exists_unlocked?(key)
          raise File::NotFoundError.new("File not found", file: key)
        end

        @pending_times[key] = mtime
        @modified = true
        should_flush = @auto_flush
      end

      flush if should_flush
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      raise NotImplementedError.new("ZIP files do not support hard links")
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      raise NotImplementedError.new("ZIP files do not support symbolic links")
    end

    def readlink(path : Path | String) : String
      raise NotImplementedError.new("ZIP files do not support symbolic links")
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      raise VFS::ReadOnlyError.new("mkdir", path.to_s) if @readonly
      key = normalize_path(path)
      key = key.chomp('/') unless key == "/"

      should_flush = false
      @lock.write do
        if dir_exists_unlocked?(key)
          raise File::AlreadyExistsError.new("Directory already exists", file: key)
        end

        parent = File.dirname(key)
        unless parent == "/" || dir_exists_unlocked?(parent)
          raise File::NotFoundError.new("Parent directory not found", file: parent)
        end

        @deleted_dirs.delete(key)
        @pending_dirs.add(key)
        @modified = true
        should_flush = @auto_flush
      end

      flush if should_flush
    end

    def rmdir(path : Path | String) : Nil
      raise VFS::ReadOnlyError.new("rmdir", path.to_s) if @readonly
      key = normalize_path(path)
      key = key.chomp('/') unless key == "/"

      should_flush = false
      @lock.write do
        raise File::Error.new("Cannot remove root directory", file: key) if key == "/"
        unless dir_exists_unlocked?(key)
          raise File::NotFoundError.new("Directory not found", file: key)
        end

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

        @deleted_dirs.add(key)
        @pending_dirs.delete(key)
        @modified = true
        should_flush = @auto_flush
      end

      flush if should_flush
    end

    def entries(path : Path | String) : Array(String)
      key = normalize_path(path)
      key = key.chomp('/') unless key == "/"

      @lock.read do
        unless dir_exists_unlocked?(key)
          raise File::NotFoundError.new("Directory not found", file: path.to_s)
        end

        seen = Set(String).new
        result = [".", ".."]
        prefix = key == "/" ? "/" : "#{key}/"

        @entries.each_key do |entry_path|
          next if @deleted_files.includes?(entry_path)
          if entry_path.starts_with?(prefix)
            rest = entry_path[prefix.size..]
            if name = rest.split('/').first?
              result << name if seen.add?(name)
            end
          end
        end

        @pending_files.each_key do |file_path|
          if file_path.starts_with?(prefix)
            rest = file_path[prefix.size..]
            if name = rest.split('/').first?
              result << name if seen.add?(name)
            end
          end
        end

        @dirs.each do |dir_path|
          next if dir_path == key
          next if @deleted_dirs.includes?(dir_path)
          if dir_path.starts_with?(prefix)
            rest = dir_path[prefix.size..]
            if name = rest.split('/').first?
              result << name if seen.add?(name)
            end
          end
        end

        @pending_dirs.each do |dir_path|
          next if dir_path == key
          if dir_path.starts_with?(prefix)
            rest = dir_path[prefix.size..]
            if name = rest.split('/').first?
              result << name if seen.add?(name)
            end
          end
        end

        result
      end
    end

    def temp_directory : String
      raise NotImplementedError.new("ZIP files do not support temp directories")
    end

    # Flushes buffered modifications to the underlying IO.
    # When backed by a `::File`, writes to a temporary file, calls `fsync`, and
    # atomically renames over the original archive.
    def flush : Nil
      @lock.write do
        flush_unlocked
      end
    end

    private def flush_unlocked : Nil
      return unless @modified
      return if @readonly

      new_zip_io = IO::Memory.new

      Compress::Zip::Writer.open(new_zip_io) do |zip|
        @entries.each do |path, entry|
          next if @deleted_files.includes?(path)
          next if @pending_files.has_key?(path)

          filename = path.lstrip('/')
          data = read_entry_bounded_unlocked(entry)
          zip.add(filename, IO::Memory.new(data))
        end

        @pending_files.each do |path, content|
          filename = path.lstrip('/')
          zip.add(filename, IO::Memory.new(content))
        end

        @pending_dirs.each do |path|
          next if @deleted_dirs.includes?(path)
          filename = path.lstrip('/') + "/"
          zip.add_dir(filename)
        end

        @dirs.each do |path|
          next if path == "/"
          next if @deleted_dirs.includes?(path)
          next if @pending_dirs.includes?(path)
          filename = path.lstrip('/') + "/"
          zip.add_dir(filename)
        end
      end

      new_zip_io.rewind

      if file_io = @io.as?(::File)
        file_path = file_io.path
        tmp_path = "#{file_path}.tmp.#{Random::Secure.hex(8)}"
        begin
          ::File.open(tmp_path, "w") do |tmp|
            IO.copy(new_zip_io, tmp)
            tmp.flush
            tmp.fsync
          end
          file_io.close unless file_io.closed?
          ::File.rename(tmp_path, file_path)
          @io = ::File.open(file_path, "r+")
        rescue ex
          ::File.delete?(tmp_path)
          raise ex
        end
      elsif mem_io = @io.as?(IO::Memory)
        mem_io.clear
        IO.copy(new_zip_io, mem_io)
        mem_io.rewind
      else
        @io.rewind if @io.responds_to?(:rewind)
        IO.copy(new_zip_io, @io)
        @io.rewind if @io.responds_to?(:rewind)
      end

      @zip = Compress::Zip::File.new(@io)
      @entries.clear
      @dirs.clear
      build_index!

      @pending_files.clear
      @pending_dirs.clear
      @deleted_files.clear
      @deleted_dirs.clear
      @pending_times.clear
      @modified = false
    end

    # Flushes any pending modifications (unless read-only) and marks this
    # provider closed. Idempotent.
    def close : Nil
      return if @closed.swap(true)
      @lock.write do
        flush_unlocked if @modified && !@readonly
      end
    end

    # Returns `true` if `#close` has been called.
    def closed? : Bool
      @closed.get
    end

    # === CAPABILITY OVERRIDES ===

    def readonly? : Bool
      @readonly
    end

    def supports_permissions? : Bool
      false
    end

    def supports_exclusive_create? : Bool
      !@readonly
    end

    def supports_temp_directory? : Bool
      false
    end
  end
end
