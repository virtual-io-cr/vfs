module VFS
  # Drop-in replacement for Crystal's `File` class methods backed by a `VFS::FileSystem`.
  #
  # Accessed via `vfs.file`. Relative paths are resolved against the current
  # fiber's virtual working directory (`vfs.dir.current`).
  #
  # ```
  # vfs = VFS.memory
  # vfs.file.write("/hello.txt", "Hello!")
  # vfs.file.read("/hello.txt")    # => "Hello!"
  # vfs.file.exists?("/hello.txt") # => true
  # ```
  class FileProxy
    @vfs : FileSystem

    # Creates a `FileProxy` bound to `vfs`.
    def initialize(@vfs : FileSystem)
    end

    private def provider : Provider
      @vfs.provider
    end

    private def resolve(path : Path | String) : String
      @vfs.resolve_path(path)
    end

    # === FILE I/O ===

    # Opens the file at `path` with the given `mode` (e.g. `"r"`, `"w"`, `"a"`,
    # `"r+"`, `"w+"`, `"a+"`) and returns a `VirtualFile`.
    #
    # ```
    # file = vfs.file.open("/data.txt", "w")
    # file.puts "hello"
    # file.close
    # ```
    @[Logit::Log(log_return: false)]
    def open(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
             encoding = nil, invalid = nil, blocking = false) : VirtualFile
      resolved = resolve(path)
      handle = provider.open(resolved, mode)
      VirtualFile.new(resolved, handle, self)
    end

    # Opens the file at `path`, yields the `VirtualFile` to the block, and
    # ensures the handle is closed when the block returns.
    #
    # ```
    # vfs.file.open("/data.txt", "w") { |f| f.puts "hello" }
    # ```
    def open(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
             encoding = nil, invalid = nil, blocking = false, &)
      file = open(path, mode, perm, encoding, invalid, blocking)
      begin
        yield file
      ensure
        file.close
      end
    end

    # Reads and returns the full contents of the file at `path` as a `String`.
    @[Logit::Log(log_return: false)]
    def read(path : Path | String, encoding = nil, invalid = nil, blocking = false) : String
      provider.read(resolve(path))
    end

    # Writes `content` (`String`, `Bytes`, `IO`, or any printable object) to `path`.
    @[Logit::Log(redact: ["content"], log_return: false)]
    def write(path : Path | String, content, perm = File::DEFAULT_CREATE_PERMISSIONS,
              encoding = nil, invalid = nil, mode = "w", blocking = false) : Nil
      provider.write(resolve(path), content, mode)
    end

    # Reads all lines of the file at `path` into an `Array(String)`.
    @[Logit::Log(log_return: false)]
    def read_lines(path : Path | String, encoding = nil, invalid = nil, chomp = true, blocking = false) : Array(String)
      provider.read_lines(resolve(path), encoding, invalid, chomp)
    end

    # Iterates over each line in the file at `path`, yielding it to the block.
    @[Logit::Log(log_return: false)]
    def each_line(path : Path | String, encoding = nil, invalid = nil, chomp = true, blocking = false, &block : String ->) : Nil
      provider.each_line(resolve(path), encoding, invalid, chomp, &block)
    end

    # Alias for `#open` matching Crystal's `File.new` API.
    def new(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
            encoding = nil, invalid = nil, blocking = false) : VirtualFile
      open(path, mode, perm, encoding, invalid, blocking)
    end

    # Block alias for `#open` matching Crystal's `File.new` API.
    def new(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
            encoding = nil, invalid = nil, blocking = false, &)
      open(path, mode, perm, encoding, invalid, blocking) do |file|
        yield file
      end
    end

    # Creates an IPC pipe returning `{read_file, write_file}`.
    # Only supported by `LocalProvider`; raises `NotImplementedError` on other providers.
    @[Logit::Log(log_return: false)]
    def pipe(read_blocking = false, write_blocking = false) : Tuple(VirtualFile, VirtualFile)
      provider.pipe(read_blocking, write_blocking)
    end

    # === QUERY OPERATIONS ===

    # Returns `true` if a file, directory, or symlink target exists at `path`.
    @[Logit::Log(log_return: false)]
    def exists?(path : Path | String) : Bool
      provider.exists?(resolve(path))
    end

    # Returns `true` if `path` exists and is a regular file.
    @[Logit::Log(log_return: false)]
    def file?(path : Path | String) : Bool
      provider.file?(resolve(path))
    end

    # Returns `true` if `path` exists and is a directory.
    @[Logit::Log(log_return: false)]
    def directory?(path : Path | String) : Bool
      provider.directory?(resolve(path))
    end

    # Returns `true` if `path` is a symbolic link.
    @[Logit::Log(log_return: false)]
    def symlink?(path : Path | String) : Bool
      provider.symlink?(resolve(path))
    end

    # Returns `true` if `path` is an empty file or empty directory.
    @[Logit::Log(log_return: false)]
    def empty?(path : Path | String) : Bool
      provider.empty?(resolve(path))
    end

    # Returns `true` if `path` has execute permissions.
    @[Logit::Log(log_return: false)]
    def executable?(path : Path | String) : Bool
      provider.executable?(resolve(path))
    end

    # Returns `true` if `path` has read permissions.
    @[Logit::Log(log_return: false)]
    def readable?(path : Path | String) : Bool
      provider.readable?(resolve(path))
    end

    # Returns `true` if `path` has write permissions.
    @[Logit::Log(log_return: false)]
    def writable?(path : Path | String) : Bool
      provider.writable?(resolve(path))
    end

    # Returns the byte size of the file at `path`.
    @[Logit::Log(log_return: false)]
    def size(path : Path | String) : Int64
      provider.size(resolve(path))
    end

    # Returns `VFS::FileInfo` metadata for `path`, raising `File::NotFoundError` if missing.
    @[Logit::Log(log_return: false)]
    def info(path : Path | String, follow_symlinks = true) : VFS::FileInfo
      provider.info(resolve(path), follow_symlinks)
    end

    # Returns `VFS::FileInfo` metadata for `path`, or `nil` if missing.
    @[Logit::Log(log_return: false)]
    def info?(path : Path | String, follow_symlinks = true) : VFS::FileInfo?
      provider.info?(resolve(path), follow_symlinks)
    end

    # === FILE OPERATIONS ===

    # Deletes the file or symlink at `path`.
    @[Logit::Log(log_return: false)]
    def delete(path : Path | String) : Nil
      provider.delete_file(resolve(path))
    end

    # Deletes `path`, returning `true` on success or `false` if deletion fails.
    @[Logit::Log(log_return: false)]
    def delete?(path : Path | String) : Bool
      provider.delete?(resolve(path))
    end

    # Renames or moves `old_path` to `new_path`.
    @[Logit::Log(log_return: false)]
    def rename(old_path : Path | String, new_path : Path | String) : Nil
      provider.rename(resolve(old_path), resolve(new_path))
    end

    # Copies `src` to `dst`, preserving permissions when supported by the provider.
    @[Logit::Log(log_return: false)]
    def copy(src : Path | String, dst : Path | String) : Nil
      provider.copy(resolve(src), resolve(dst))
    end

    # Creates an empty file at `path` or updates its access and modification times to `time`.
    @[Logit::Log(log_return: false)]
    def touch(path : Path | String, time : Time = Time.utc) : Nil
      provider.touch(resolve(path), time)
    end

    # === PERMISSIONS & OWNERSHIP ===

    # Changes permissions on `path`.
    @[Logit::Log(log_return: false)]
    def chmod(path : Path | String, permissions : File::Permissions | Int) : Nil
      perms = permissions.is_a?(Int) ? File::Permissions.new(permissions) : permissions
      provider.chmod(resolve(path), perms)
    end

    # Changes owner (`uid`) and group (`gid`) on `path`.
    @[Logit::Log(log_return: false)]
    def chown(path : Path | String, uid : Int = -1, gid : Int = -1, follow_symlinks = false) : Nil
      provider.chown(resolve(path), uid, gid)
    end

    # Updates access (`atime`) and modification (`mtime`) timestamps on `path`.
    @[Logit::Log(log_return: false)]
    def utime(atime : Time, mtime : Time, path : Path | String) : Nil
      provider.utime(resolve(path), atime, mtime)
    end

    # === LINKS ===

    # Creates a hard link at `new_path` pointing to `old_path`.
    @[Logit::Log(log_return: false)]
    def link(old_path : Path | String, new_path : Path | String) : Nil
      provider.link(resolve(old_path), resolve(new_path))
    end

    # Creates a symbolic link at `new_path` pointing to `old_path`.
    @[Logit::Log(log_return: false)]
    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      target = old_path.to_s
      raise ArgumentError.new("Path contains null byte") if target.includes?('\0')
      provider.symlink(target, resolve(new_path))
    end

    # Returns the target of the symbolic link at `path`.
    @[Logit::Log(log_return: false)]
    def readlink(path : Path | String) : String
      provider.readlink(resolve(path))
    end

    # Returns the target of the symbolic link at `path`, or `nil` if not a symlink.
    @[Logit::Log(log_return: false)]
    def readlink?(path : Path | String) : String?
      provider.readlink?(resolve(path))
    end

    # Resolves all symbolic links and relative components in `path`.
    @[Logit::Log(log_return: false)]
    def realpath(path : Path | String) : String
      provider.realpath(resolve(path))
    end

    # Alias for `#realpath`.
    @[Logit::Log(log_return: false)]
    def real_path(path : Path | String) : String
      provider.real_path(resolve(path))
    end

    # === FILE SYNC ===

    # Flushes file data (and optionally metadata) to durable storage.
    # Only supported by `LocalProvider`.
    @[Logit::Log(log_return: false)]
    def fsync(path : Path | String, handle : IO, flush_metadata = true) : Nil
      provider.fsync(resolve(path), handle, flush_metadata)
    end

    # === FILE LOCKING ===

    # Acquires an exclusive advisory lock on `handle`.
    @[Logit::Log(log_return: false)]
    def flock_exclusive(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      provider.flock_exclusive(resolve(path), handle, blocking)
    end

    # Acquires a shared advisory lock on `handle`.
    @[Logit::Log(log_return: false)]
    def flock_shared(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      provider.flock_shared(resolve(path), handle, blocking)
    end

    # Releases an advisory lock held on `handle`.
    @[Logit::Log(log_return: false)]
    def flock_unlock(path : Path | String, handle : IO) : Nil
      provider.flock_unlock(resolve(path), handle)
    end

    # === COMPARISON ===

    # Returns `true` if `path1` and `path2` refer to the same underlying file.
    @[Logit::Log(log_return: false)]
    def same?(path1 : Path | String, path2 : Path | String, follow_symlinks = false) : Bool
      provider.same?(resolve(path1), resolve(path2), follow_symlinks)
    end

    # Returns `true` if `path1` and `path2` contain identical byte contents.
    @[Logit::Log(log_return: false)]
    def same_content?(path1 : Path | String, path2 : Path | String) : Bool
      provider.same_content?(resolve(path1), resolve(path2))
    end

    # === TEMPORARY FILES ===

    # Creates and opens a uniquely named temporary file in `dir` (or the
    # provider's `#temp_directory`).
    # NOTE: unnamed splats break Logit annotations
    # @[Logit::Log(log_return: false)]
    def tempfile(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil,
                 encoding = nil, invalid = nil, blocking = false) : VirtualFile
      dir_resolved = dir ? resolve(dir) : provider.temp_directory
      handle = provider.tempfile(prefix, suffix, dir: dir_resolved, encoding: encoding, invalid: invalid)
      path = if handle.responds_to?(:path)
               handle.path.to_s
             else
               provider.tempname(prefix, suffix, dir: dir_resolved)
             end
      VirtualFile.new(path, handle, self)
    end

    # Creates a temporary file, yields it to the block, and closes it on exit.
    def tempfile(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil,
                 encoding = nil, invalid = nil, blocking = false, &)
      file = tempfile(prefix, suffix, dir: dir, encoding: encoding, invalid: invalid, blocking: blocking)
      begin
        yield file
      ensure
        file.close
      end
    end

    # Generates a unique temporary file path inside `dir` (without creating it).
    # NOTE: unnamed splats break Logit annotations
    # @[Logit::Log(log_return: false)]
    def tempname(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil) : String
      dir_resolved = dir ? resolve(dir) : provider.temp_directory
      provider.tempname(prefix, suffix, dir: dir_resolved)
    end

    # === PURE PATH OPERATIONS (no provider needed) ===

    # Returns the final component of `path`, optionally stripping `suffix`.
    @[Logit::Log(log_return: false)]
    def basename(path : Path | String, suffix : String? = nil) : String
      p = Path.new(path)
      suffix ? p.basename(suffix) : p.basename
    end

    # Returns all components of `path` except the final one.
    @[Logit::Log(log_return: false)]
    def dirname(path : Path | String) : String
      Path.new(path).dirname
    end

    # Returns the file extension of `path` (including leading `.`), or `""`.
    @[Logit::Log(log_return: false)]
    def extname(path : Path | String) : String
      Path.new(path).extension
    end

    # Joins path segments using the platform separator.
    @[Logit::Log(log_return: false)]
    def join(*parts : String | Path) : String
      return "" if parts.empty?
      Path.new(parts.first.to_s, *parts[1..].map(&.to_s)).to_s
    end

    # Joins an enumerable of path segments.
    @[Logit::Log(log_return: false)]
    def join(parts : Enumerable(String | Path)) : String
      parts_array = parts.to_a
      return "" if parts_array.empty?
      Path.new(parts_array.first.to_s, *parts_array[1..].map(&.to_s)).to_s
    end

    # Expands `path` relative to `dir` (defaults to the fiber-local virtual CWD).
    # NOTE: unnamed splats break Logit annotations
    # @[Logit::Log(log_return: false)]
    def expand_path(path : Path | String, dir : Path | String? = nil, *, home : Bool | String = false) : String
      base_dir = dir ? resolve(dir) : @vfs.current_dir
      Path.new(path).expand(base_dir, home: home).to_s
    end

    # Returns `true` if `path` matches the glob `pattern`.
    @[Logit::Log(log_return: false)]
    def match?(pattern : String, path : Path | String, flags : File::MatchOptions = File::MatchOptions::None) : Bool
      File.match?(pattern, path.to_s)
    end
  end
end
