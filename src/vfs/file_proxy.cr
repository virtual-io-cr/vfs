module VFS
  # FileProxy provides all File static methods using a VFS provider.
  # Accessed via `vfs.file`.
  class FileProxy
    @vfs : FileSystem

    def initialize(@vfs : FileSystem)
    end

    private def provider : Provider
      @vfs.provider
    end

    private def resolve(path : Path | String) : String
      @vfs.resolve_path(path)
    end

    # === FILE I/O ===

    @[Logit::Log(log_return: false)]
    def open(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
             encoding = nil, invalid = nil, blocking = false) : VirtualFile
      resolved = resolve(path)
      handle = provider.open(resolved, mode)
      VirtualFile.new(resolved, handle, self)
    end

    def open(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
             encoding = nil, invalid = nil, blocking = false, &)
      file = open(path, mode, perm, encoding, invalid, blocking)
      begin
        yield file
      ensure
        file.close
      end
    end

    @[Logit::Log(log_return: false)]
    def read(path : Path | String, encoding = nil, invalid = nil, blocking = false) : String
      provider.read(resolve(path))
    end

    @[Logit::Log(redact: ["content"], log_return: false)]
    def write(path : Path | String, content, perm = File::DEFAULT_CREATE_PERMISSIONS,
              encoding = nil, invalid = nil, mode = "w", blocking = false) : Nil
      provider.write(resolve(path), content, mode)
    end

    @[Logit::Log(log_return: false)]
    def read_lines(path : Path | String, encoding = nil, invalid = nil, chomp = true, blocking = false) : Array(String)
      provider.read_lines(resolve(path), encoding, invalid, chomp)
    end

    @[Logit::Log(log_return: false)]
    def each_line(path : Path | String, encoding = nil, invalid = nil, chomp = true, blocking = false, &block : String ->) : Nil
      provider.each_line(resolve(path), encoding, invalid, chomp, &block)
    end

    # Alias for open to match Crystal's File.new API
    def new(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
            encoding = nil, invalid = nil, blocking = false) : VirtualFile
      open(path, mode, perm, encoding, invalid, blocking)
    end

    def new(path : Path | String, mode = "r", perm = File::DEFAULT_CREATE_PERMISSIONS,
            encoding = nil, invalid = nil, blocking = false, &)
      open(path, mode, perm, encoding, invalid, blocking) do |file|
        yield file
      end
    end

    # Creates a pipe for inter-process communication
    # Only supported by LocalProvider
    @[Logit::Log(log_return: false)]
    def pipe(read_blocking = false, write_blocking = false) : Tuple(VirtualFile, VirtualFile)
      provider.pipe(read_blocking, write_blocking)
    end

    # === QUERY OPERATIONS ===

    @[Logit::Log(log_return: false)]
    def exists?(path : Path | String) : Bool
      provider.exists?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def file?(path : Path | String) : Bool
      provider.file?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def directory?(path : Path | String) : Bool
      provider.directory?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def symlink?(path : Path | String) : Bool
      provider.symlink?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def empty?(path : Path | String) : Bool
      provider.empty?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def executable?(path : Path | String) : Bool
      provider.executable?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def readable?(path : Path | String) : Bool
      provider.readable?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def writable?(path : Path | String) : Bool
      provider.writable?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def size(path : Path | String) : Int64
      provider.size(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def info(path : Path | String, follow_symlinks = true) : VFS::FileInfo
      provider.info(resolve(path), follow_symlinks)
    end

    @[Logit::Log(log_return: false)]
    def info?(path : Path | String, follow_symlinks = true) : VFS::FileInfo?
      provider.info?(resolve(path), follow_symlinks)
    end

    # === FILE OPERATIONS ===

    @[Logit::Log(log_return: false)]
    def delete(path : Path | String) : Nil
      provider.delete_file(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def delete?(path : Path | String) : Bool
      provider.delete?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def rename(old_path : Path | String, new_path : Path | String) : Nil
      provider.rename(resolve(old_path), resolve(new_path))
    end

    @[Logit::Log(log_return: false)]
    def copy(src : Path | String, dst : Path | String) : Nil
      provider.copy(resolve(src), resolve(dst))
    end

    @[Logit::Log(log_return: false)]
    def touch(path : Path | String, time : Time = Time.utc) : Nil
      provider.touch(resolve(path), time)
    end

    # === PERMISSIONS & OWNERSHIP ===

    @[Logit::Log(log_return: false)]
    def chmod(path : Path | String, permissions : File::Permissions | Int) : Nil
      perms = permissions.is_a?(Int) ? File::Permissions.new(permissions) : permissions
      provider.chmod(resolve(path), perms)
    end

    @[Logit::Log(log_return: false)]
    def chown(path : Path | String, uid : Int = -1, gid : Int = -1, follow_symlinks = false) : Nil
      provider.chown(resolve(path), uid, gid)
    end

    @[Logit::Log(log_return: false)]
    def utime(atime : Time, mtime : Time, path : Path | String) : Nil
      provider.utime(resolve(path), atime, mtime)
    end

    # === LINKS ===

    @[Logit::Log(log_return: false)]
    def link(old_path : Path | String, new_path : Path | String) : Nil
      provider.link(resolve(old_path), resolve(new_path))
    end

    @[Logit::Log(log_return: false)]
    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      target = old_path.to_s
      raise ArgumentError.new("Path contains null byte") if target.includes?('\0')
      provider.symlink(target, resolve(new_path))
    end

    @[Logit::Log(log_return: false)]
    def readlink(path : Path | String) : String
      provider.readlink(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def readlink?(path : Path | String) : String?
      provider.readlink?(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def realpath(path : Path | String) : String
      provider.realpath(resolve(path))
    end

    @[Logit::Log(log_return: false)]
    def real_path(path : Path | String) : String
      provider.real_path(resolve(path))
    end

    # === FILE SYNC ===

    # Flush file data and metadata to disk
    @[Logit::Log(log_return: false)]
    def fsync(path : Path | String, handle : IO, flush_metadata = true) : Nil
      provider.fsync(resolve(path), handle, flush_metadata)
    end

    # === FILE LOCKING ===

    @[Logit::Log(log_return: false)]
    def flock_exclusive(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      provider.flock_exclusive(resolve(path), handle, blocking)
    end

    @[Logit::Log(log_return: false)]
    def flock_shared(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      provider.flock_shared(resolve(path), handle, blocking)
    end

    @[Logit::Log(log_return: false)]
    def flock_unlock(path : Path | String, handle : IO) : Nil
      provider.flock_unlock(resolve(path), handle)
    end

    # === COMPARISON ===

    @[Logit::Log(log_return: false)]
    def same?(path1 : Path | String, path2 : Path | String, follow_symlinks = false) : Bool
      provider.same?(resolve(path1), resolve(path2), follow_symlinks)
    end

    @[Logit::Log(log_return: false)]
    def same_content?(path1 : Path | String, path2 : Path | String) : Bool
      provider.same_content?(resolve(path1), resolve(path2))
    end

    # === TEMPORARY FILES ===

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

    def tempfile(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil,
                 encoding = nil, invalid = nil, blocking = false, &)
      file = tempfile(prefix, suffix, dir: dir, encoding: encoding, invalid: invalid, blocking: blocking)
      begin
        yield file
      ensure
        file.close
      end
    end

    # NOTE: unnamed splats break Logit annotations
    # @[Logit::Log(log_return: false)]
    def tempname(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil) : String
      dir_resolved = dir ? resolve(dir) : provider.temp_directory
      provider.tempname(prefix, suffix, dir: dir_resolved)
    end

    # === PURE PATH OPERATIONS (no provider needed) ===

    @[Logit::Log(log_return: false)]
    def basename(path : Path | String, suffix : String? = nil) : String
      p = Path.new(path)
      suffix ? p.basename(suffix) : p.basename
    end

    @[Logit::Log(log_return: false)]
    def dirname(path : Path | String) : String
      Path.new(path).dirname
    end

    @[Logit::Log(log_return: false)]
    def extname(path : Path | String) : String
      Path.new(path).extension
    end

    @[Logit::Log(log_return: false)]
    def join(*parts : String | Path) : String
      return "" if parts.empty?
      Path.new(parts.first.to_s, *parts[1..].map(&.to_s)).to_s
    end

    @[Logit::Log(log_return: false)]
    def join(parts : Enumerable(String | Path)) : String
      parts_array = parts.to_a
      return "" if parts_array.empty?
      Path.new(parts_array.first.to_s, *parts_array[1..].map(&.to_s)).to_s
    end

    # NOTE: unnamed splats break Logit annotations
    # @[Logit::Log(log_return: false)]
    def expand_path(path : Path | String, dir : Path | String? = nil, *, home : Bool | String = false) : String
      base_dir = dir ? resolve(dir) : @vfs.current_dir
      Path.new(path).expand(base_dir, home: home).to_s
    end

    @[Logit::Log(log_return: false)]
    def match?(pattern : String, path : Path | String, flags : File::MatchOptions = File::MatchOptions::None) : Bool
      File.match?(pattern, path.to_s)
    end
  end
end
