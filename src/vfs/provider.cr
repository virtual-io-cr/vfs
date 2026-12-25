require "random/secure"

module VFS
  # Raised when attempting a mutating operation on a read-only filesystem provider.
  class ReadOnlyError < Exception
    # Creates a `ReadOnlyError` describing the disallowed `operation` and optional `path`.
    def initialize(operation : String, path : String? = nil)
      if path
        super("Cannot #{operation}: #{path} (read-only filesystem)")
      else
        super("Cannot #{operation}: read-only filesystem")
      end
    end
  end

  # Abstract base class for filesystem providers.
  #
  # Concrete providers implement the essential primitives (open, info, delete,
  # rename, metadata, links, directories, and temp directory) and inherit
  # high-level default implementations for convenience operations.
  abstract class Provider
    # === ESSENTIAL PRIMITIVES (must implement) ===

    # Opens the file at `path` with the given `mode` and returns an `IO` handle.
    #
    # Modes are those of `File.open`, plus `"x"` and `"x+"` (optionally with
    # `b`), which create a file for writing, or for reading and writing, and
    # raise `File::AlreadyExistsError` if anything exists at `path`, including
    # a symbolic link. Checking and creating are one atomic step. Providers for
    # which `#supports_exclusive_create?` is false raise for these modes.
    abstract def open(path : Path | String, mode : String) : IO

    # Returns metadata for `path`, raising if the entry does not exist.
    abstract def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo

    # Returns metadata for `path`, or `nil` if the entry does not exist.
    abstract def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?

    # Deletes the file at `path`.
    abstract def delete_file(path : Path | String) : Nil

    # Renames or moves `old_path` to `new_path`.
    abstract def rename(old_path : Path | String, new_path : Path | String) : Nil

    # Changes the permission bits of `path` to `permissions`.
    abstract def chmod(path : Path | String, permissions : File::Permissions) : Nil

    # Changes the owner (`uid`) and group (`gid`) of `path`.
    abstract def chown(path : Path | String, uid : Int, gid : Int) : Nil

    # Sets the access (`atime`) and modification (`mtime`) timestamps of `path`.
    abstract def utime(path : Path | String, atime : Time, mtime : Time) : Nil

    # Creates a hard link at `new_path` pointing to `old_path`.
    abstract def link(old_path : Path | String, new_path : Path | String) : Nil

    # Creates a symbolic link at `new_path` pointing to `old_path`.
    abstract def symlink(old_path : Path | String, new_path : Path | String) : Nil

    # Returns the target path of the symbolic link at `path`.
    abstract def readlink(path : Path | String) : String

    # Creates a directory at `path` with the given `mode` permissions.
    abstract def mkdir(path : Path | String, mode : File::Permissions) : Nil

    # Removes the empty directory at `path`.
    abstract def rmdir(path : Path | String) : Nil

    # Returns all entry names in the directory at `path` (including `.` and `..` when applicable).
    abstract def entries(path : Path | String) : Array(String)

    # Returns the default temporary directory path for this provider.
    abstract def temp_directory : String

    # === DEFAULT IMPLEMENTATIONS (can override for optimization) ===

    # === CAPABILITY DETECTION ===
    # These methods allow conditional test execution based on provider capabilities

    # Indicates whether this provider is read-only
    def readonly? : Bool
      false
    end

    # Indicates whether this provider supports symbolic links
    def supports_symlinks? : Bool
      false
    end

    # Indicates whether this provider supports hard links
    def supports_hard_links? : Bool
      false
    end

    # Indicates whether this provider supports file permissions (chmod)
    # Providers that don't support permissions should override this to return false
    def supports_permissions? : Bool
      true
    end

    # Alias for backwards compatibility
    def supports_chmod? : Bool
      supports_permissions?
    end

    # Indicates whether this provider supports chown (change ownership)
    def supports_chown? : Bool
      false
    end

    # Indicates whether `#open` supports the exclusive modes `"x"` and `"x+"`
    def supports_exclusive_create? : Bool
      false
    end

    # Indicates whether this provider supports file locking
    def supports_locking? : Bool
      false
    end

    # Indicates whether this provider supports fsync (flush to disk)
    def supports_fsync? : Bool
      false
    end

    # Indicates whether this provider supports temp directories
    def supports_temp_directory? : Bool
      true
    end

    # Indicates whether this provider supports setting file modification times
    # S3 and similar providers may not support arbitrary timestamps
    def supports_utime? : Bool
      true
    end

    # Indicates whether delete_file raises File::NotFoundError for missing files
    # S3 delete is idempotent (doesn't raise error for non-existent files)
    def delete_raises_on_missing? : Bool
      true
    end

    # Indicates whether mkdir raises File::AlreadyExistsError for existing directories
    # S3 mkdir is idempotent (PUT is idempotent)
    def mkdir_raises_on_exists? : Bool
      true
    end

    # Read entire file content
    def read(path : Path | String) : String
      io = open(path, "r")
      begin
        io.gets_to_end
      ensure
        io.close
      end
    end

    # Write content to file
    def write(path : Path | String, content, mode = "w") : Nil
      io = open(path, mode)
      begin
        case content
        when Bytes
          io.write(content)
        when IO
          IO.copy(content, io)
        else
          io.print(content)
        end
      ensure
        io.close
      end
    end

    # Check if path exists
    def exists?(path : Path | String) : Bool
      !info?(path).nil?
    end

    # Check if path is a regular file
    def file?(path : Path | String) : Bool
      info?(path).try(&.type.file?) || false
    end

    # Check if path is a directory
    def directory?(path : Path | String) : Bool
      info?(path).try(&.type.directory?) || false
    end

    # Check if path is a symbolic link
    def symlink?(path : Path | String) : Bool
      info?(path, follow_symlinks: false).try(&.type.symlink?) || false
    end

    # Get file size
    def size(path : Path | String) : Int64
      info(path).size
    end

    # Check if file or directory is empty
    def empty?(path : Path | String) : Bool
      if directory?(path)
        children(path).empty?
      else
        size(path) == 0
      end
    end

    # Copy file with permissions
    def copy(src : Path | String, dst : Path | String) : Nil
      return if Path.new(src).normalize == Path.new(dst).normalize
      is_same = begin
        same?(src, dst, follow_symlinks: true)
      rescue
        false
      end
      return if is_same

      src_io = open(src, "r")
      begin
        dst_io = open(dst, "w")
        begin
          IO.copy(src_io, dst_io)
        ensure
          dst_io.close
        end
      ensure
        src_io.close
      end
      chmod(dst, info(src).permissions) if supports_permissions?
    end

    # Update or create file with timestamp
    def touch(path : Path | String, time : Time = Time.utc) : Nil
      if exists?(path)
        utime(path, time, time)
      else
        # Create empty file
        io = open(path, "w")
        begin
        ensure
          io.close
        end
      end
    end

    # Create directory with all parent directories
    def mkdir_p(path : Path | String, mode : File::Permissions = File::Permissions.new(0o777)) : Nil
      path_obj = Path.new(path)
      return if directory?(path_obj)

      # Create parent directories first
      if parent = path_obj.parent
        mkdir_p(parent, mode) unless directory?(parent)
      end

      # Create this directory
      begin
        mkdir(path_obj, mode)
      rescue File::AlreadyExistsError
        # Already exists, that's fine
      end
    end

    # Get directory entries without "." and ".."
    def children(path : Path | String) : Array(String)
      entries(path).reject { |e| e == "." || e == ".." }
    end

    # Delete file, return true if successful
    def delete?(path : Path | String) : Bool
      delete_file(path)
      true
    rescue
      false
    end

    # Read symlink target, return nil if not a symlink or doesn't exist
    def readlink?(path : Path | String) : String?
      readlink(path)
    rescue
      nil
    end

    # Resolve path following all symlinks
    def realpath(path : Path | String) : String
      current = Path.new(path)
      visited = Set(String).new
      max_depth = 40 # Prevent infinite loops

      max_depth.times do
        current_str = current.to_s
        return current_str unless symlink?(current_str)

        raise File::Error.new("Too many levels of symbolic links", file: path.to_s) if visited.includes?(current_str)
        visited.add(current_str)

        target = readlink(current_str)
        current = Path.new(target).absolute? ? Path.new(target) : current.parent.try { |parent_path| parent_path / target } || Path.new(target)
      end

      raise File::Error.new("Too many levels of symbolic links", file: path.to_s)
    end

    # Check if two paths refer to the same file
    def same?(path1 : Path | String, path2 : Path | String, follow_symlinks : Bool = false) : Bool
      # Normalize paths first - if they're identical, it's the same file
      resolved1 = follow_symlinks ? realpath(path1) : Path.new(path1).normalize.to_s
      resolved2 = follow_symlinks ? realpath(path2) : Path.new(path2).normalize.to_s
      return true if resolved1 == resolved2

      # Use FileInfo.same_file? for comparison
      # LocalProvider populates inode/device, others use metadata fallback
      info1 = info(path1, follow_symlinks)
      info2 = info(path2, follow_symlinks)
      info1.same_file?(info2)
    end

    # Check if two files have identical content
    def same_content?(path1 : Path | String, path2 : Path | String) : Bool
      return true if same?(path1, path2, follow_symlinks: true)

      # Compare sizes first
      size1 = size(path1)
      size2 = size(path2)
      return false if size1 != size2

      # Compare content byte by byte
      f1 = open(path1, "r")
      begin
        f2 = open(path2, "r")
        begin
          buffer1 = Bytes.new(4096)
          buffer2 = Bytes.new(4096)

          loop do
            bytes1 = f1.read(buffer1)
            bytes2 = f2.read(buffer2)

            return false if bytes1 != bytes2
            return false if buffer1[0, bytes1] != buffer2[0, bytes2]
            return true if bytes1 == 0
          end
        ensure
          f2.close
        end
      ensure
        f1.close
      end
    end

    # Read all lines from file
    def read_lines(path : Path | String, encoding = nil, invalid = nil, chomp = true) : Array(String)
      lines = [] of String
      each_line(path, encoding: encoding, invalid: invalid, chomp: chomp) do |line|
        lines << line
      end
      lines
    end

    # Iterate over each line in file
    def each_line(path : Path | String, encoding = nil, invalid = nil, chomp = true, &block : String ->) : Nil
      io = open(path, "r")
      begin
        io.each_line(chomp: chomp, &block)
      ensure
        io.close
      end
    end

    # Create a temporary file
    def tempfile(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil, encoding = nil, invalid = nil) : IO
      dir ||= temp_directory
      loop do
        filename = tempname(prefix, suffix, dir: dir)
        return open(filename, supports_exclusive_create? ? "x+" : "w+")
      rescue File::AlreadyExistsError
        # Try another name.
      end
    end

    # Generate a temporary filename
    def tempname(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil) : String
      dir ||= temp_directory
      prefix ||= "temp"
      suffix ||= ""
      random = Random::Secure.hex(16)
      Path.new(dir, "#{prefix}#{random}#{suffix}").to_s
    end

    # === PERMISSION CHECKS ===

    # Check if file is executable
    def executable?(path : Path | String) : Bool
      info?(path).try { |i| i.permissions.owner_execute? || i.permissions.group_execute? || i.permissions.other_execute? } || false
    end

    # Check if file is readable
    def readable?(path : Path | String) : Bool
      info?(path).try { |i| i.permissions.owner_read? || i.permissions.group_read? || i.permissions.other_read? } || false
    end

    # Check if file is writable
    def writable?(path : Path | String) : Bool
      info?(path).try { |i| i.permissions.owner_write? || i.permissions.group_write? || i.permissions.other_write? } || false
    end

    # Resolve real path (following symlinks)
    def real_path(path : Path | String) : String
      realpath(path)
    end

    # === PIPE AND SYNC ===

    # Create a pipe for inter-process communication
    # Returns a tuple of (read_io, write_io)
    # Only supported by LocalProvider - raises NotImplementedError by default
    def pipe(read_blocking = false, write_blocking = false) : Tuple(VirtualFile, VirtualFile)
      raise NotImplementedError.new("Pipe not supported by this provider")
    end

    # Flush file data and metadata to disk
    # Only supported by providers with real file handles (LocalProvider)
    # Other providers may no-op if they don't buffer writes
    def fsync(path : Path | String, handle : IO, flush_metadata = true) : Nil
      raise NotImplementedError.new("fsync not supported by this provider")
    end

    # === FILE LOCKING ===
    # File locking - raises NotImplementedError by default
    # Providers that support locking (LocalProvider) should override these

    # Acquire exclusive lock on file handle
    def flock_exclusive(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      raise NotImplementedError.new("File locking not supported by this provider")
    end

    # Acquire shared lock on file handle
    def flock_shared(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      raise NotImplementedError.new("File locking not supported by this provider")
    end

    # Release lock on file handle
    def flock_unlock(path : Path | String, handle : IO) : Nil
      raise NotImplementedError.new("File locking not supported by this provider")
    end
  end
end
