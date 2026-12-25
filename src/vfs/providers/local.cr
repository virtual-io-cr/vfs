require "./local/jail"

module VFS
  # Local filesystem provider wrapping Crystal's built-in `::File` and `::Dir`.
  #
  # Optionally accepts a `root` directory to enforce a sandbox jail that blocks
  # `..` path traversal, null bytes, and symlink escapes outside `root`.
  #
  # The jail holds against concurrent changes: every path is walked one directory
  # handle at a time without letting the operating system follow symbolic links,
  # and the operation is carried out relative to the last handle. Replacing a
  # directory or file with a symbolic link at any moment makes an operation fail
  # at worst, but never takes it outside `root`. What `root` itself and its parent
  # directories refer to is trusted.
  #
  # ```
  # # Unrestricted local filesystem
  # local = VFS::LocalProvider.new
  #
  # # Jailed to a canonical host directory
  # jailed = VFS::LocalProvider.new("/tmp/sandbox")
  # vfs = VFS::FileSystem.new(jailed)
  # vfs.file.write("/notes.txt", "stays inside /tmp/sandbox")
  # ```
  class LocalProvider < Provider
    @jail : Jail?

    # Creates a `LocalProvider`. When `root` is provided, it must be an existing
    # directory; all paths are resolved beneath its canonical path.
    def initialize(root : String? = nil)
      if root
        validate_no_null_bytes!(root)
        raise File::Error.new("Root path is not a directory", file: root) unless ::File.directory?(::File.realpath(root))
        @jail = Jail.new(root)
      end
    end

    # Canonicalized root jail directory, or `nil` if unrestricted.
    def root : String?
      @jail.try(&.root)
    end

    # === PRIMITIVES (delegate to File/Dir, or to the jail) ===

    def open(path : Path | String, mode : String) : IO
      path = checked(path)
      if jail = @jail
        jail.open(path, mode)
      elsif mode.starts_with?('x')
        flags = OpenMode.parse(mode).flags | LibC::O_CLOEXEC
        permissions = ::File::DEFAULT_CREATE_PERMISSIONS.value.to_i32
        fd = LocalFile.descriptor("Error opening file with mode '#{mode}'", path) { LibC.open(path, flags, permissions) }
        LocalFile.wrap(fd, path, mode)
      else
        ::File.new(path, mode)
      end
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) ||
        raise File::NotFoundError.new("Unable to get file info: No such file or directory", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      path = checked(path)
      if jail = @jail
        stat = jail.stat?(path, follow_symlinks)
      else
        stat = stat?(path, follow_symlinks)
      end
      return unless stat
      VFS::FileInfo.from_file_info(
        ::File::Info.new(stat),
        inode: stat.st_ino.to_u64!,
        device: stat.st_dev.to_u64!,
        path: path
      )
    end

    def delete_file(path : Path | String) : Nil
      path = checked(path)
      (jail = @jail) ? jail.delete(path) : ::File.delete(path)
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      old_path, new_path = checked(old_path), checked(new_path)
      (jail = @jail) ? jail.rename(old_path, new_path) : ::File.rename(old_path, new_path)
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      path = checked(path)
      (jail = @jail) ? jail.chmod(path, permissions) : ::File.chmod(path, permissions)
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      path = checked(path)
      (jail = @jail) ? jail.chown(path, uid, gid) : ::File.chown(path, uid, gid)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      path = checked(path)
      (jail = @jail) ? jail.utime(path, atime, mtime) : ::File.utime(atime, mtime, path)
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      old_path, new_path = checked(old_path), checked(new_path)
      (jail = @jail) ? jail.link(old_path, new_path) : ::File.link(old_path, new_path)
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      target, new_path = checked(old_path), checked(new_path)
      (jail = @jail) ? jail.symlink(target, new_path) : ::File.symlink(target, new_path)
    end

    def readlink(path : Path | String) : String
      path = checked(path)
      (jail = @jail) ? jail.readlink(path) : ::File.readlink(path)
    end

    # Resolves symbolic links. With a `root`, the result is relative to it.
    def realpath(path : Path | String) : String
      return super unless jail = @jail
      path = checked(path)
      begin
        jail.realpath(path)
      rescue File::NotFoundError
        Path.posix("/").join(path).normalize.to_s
      end
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      path = checked(path)
      (jail = @jail) ? jail.mkdir(path, mode) : ::Dir.mkdir(path, mode.value.to_i32)
    end

    def rmdir(path : Path | String) : Nil
      path = checked(path)
      (jail = @jail) ? jail.rmdir(path) : ::Dir.delete(path)
    end

    def entries(path : Path | String) : Array(String)
      path = checked(path)
      (jail = @jail) ? jail.entries(path) : ::Dir.entries(path)
    end

    def temp_directory : String
      return ::Dir.tempdir unless @jail
      mkdir_p("/tmp")
      "/tmp"
    end

    # Creates a temporary file only its owner can access. As with Crystal's
    # `File.tempfile`, the `#path` of the returned file is a path of the host.
    def tempfile(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil, encoding = nil, invalid = nil) : IO
      dir ||= temp_directory
      unless jail = @jail
        return ::File.tempfile(prefix, suffix, dir: checked(dir), encoding: encoding, invalid: invalid)
      end
      mkdir_p(dir)
      loop do
        path = checked(tempname(prefix, suffix, dir: dir))
        return jail.open(path, "x+", File::Permissions.new(0o600), encoding, invalid)
      rescue File::AlreadyExistsError
        # Try another name.
      end
    end

    # === PIPE AND SYNC ===

    # Create a pipe for inter-process communication
    def pipe(read_blocking = false, write_blocking = false) : Tuple(VirtualFile, VirtualFile)
      read_io, write_io = ::File.pipe(read_blocking: read_blocking, write_blocking: write_blocking)
      proxy = FileProxy.new(FileSystem.new(self))
      read_file = VirtualFile.new("<pipe:read>", read_io, proxy)
      write_file = VirtualFile.new("<pipe:write>", write_io, proxy)
      {read_file, write_file}
    end

    # Flush file data and metadata to disk
    def fsync(path : Path | String, handle : IO, flush_metadata = true) : Nil
      if handle.is_a?(::File)
        handle.fsync(flush_metadata)
      else
        raise NotImplementedError.new("fsync requires a real File handle")
      end
    end

    # === PERMISSION CHECKS (override for accurate system checks) ===

    def executable?(path : Path | String) : Bool
      path = checked(path)
      (jail = @jail) ? jail.accessible?(path, LibC::X_OK) : ::File::Info.executable?(path)
    end

    def readable?(path : Path | String) : Bool
      path = checked(path)
      (jail = @jail) ? jail.accessible?(path, LibC::R_OK) : ::File::Info.readable?(path)
    end

    def writable?(path : Path | String) : Bool
      path = checked(path)
      (jail = @jail) ? jail.accessible?(path, LibC::W_OK) : ::File::Info.writable?(path)
    end

    # === FILE LOCKING (delegate to real File handle) ===

    def flock_exclusive(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      if handle.is_a?(::File)
        handle.flock_exclusive(blocking)
      else
        raise NotImplementedError.new("File locking requires a real File handle")
      end
    end

    def flock_shared(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      if handle.is_a?(::File)
        handle.flock_shared(blocking)
      else
        raise NotImplementedError.new("File locking requires a real File handle")
      end
    end

    def flock_unlock(path : Path | String, handle : IO) : Nil
      if handle.is_a?(::File)
        handle.flock_unlock
      else
        raise NotImplementedError.new("File locking requires a real File handle")
      end
    end

    # === CAPABILITY OVERRIDES ===

    def supports_symlinks? : Bool
      true
    end

    def supports_hard_links? : Bool
      true
    end

    def supports_chown? : Bool
      true
    end

    def supports_locking? : Bool
      true
    end

    def supports_fsync? : Bool
      true
    end

    def supports_exclusive_create? : Bool
      true
    end

    private def validate_no_null_bytes!(path : String) : Nil
      raise ArgumentError.new("Path contains null byte") if path.includes?('\0')
    end

    private def checked(path : Path | String) : String
      path.to_s.tap { |string| validate_no_null_bytes!(string) }
    end

    private def stat?(path : String, follow : Bool) : LibC::Stat?
      stat = uninitialized LibC::Stat
      flags = follow ? 0 : LibVFSAt::AT_SYMLINK_NOFOLLOW
      return stat if LibVFSAt.fstatat(LibC::AT_FDCWD, path, pointerof(stat), flags) == 0
      raise File::Error.from_os_error("Unable to get file info", Errno.value, file: path) unless File::NotFoundError.os_error?(Errno.value)
    end
  end
end
