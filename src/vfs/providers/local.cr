module VFS
  # LocalProvider wraps Crystal's built-in File and Dir for local filesystem access.
  # Only implements the ~14 essential primitives; inherits ~35 default implementations.
  class LocalProvider < Provider
    # === PRIMITIVES (delegate to File/Dir) ===

    def open(path : Path | String, mode : String) : IO
      File.new(path, mode)
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      real_info = File.info(path.to_s, follow_symlinks: follow_symlinks)

      # Get inode and device using LibC stat
      stat = uninitialized LibC::Stat
      if follow_symlinks
        LibC.stat(path.to_s, pointerof(stat))
      else
        LibC.lstat(path.to_s, pointerof(stat))
      end

      VFS::FileInfo.from_file_info(
        real_info,
        inode: stat.st_ino.to_u64,
        device: stat.st_dev.to_u64,
        path: path.to_s
      )
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      if real_info = File.info?(path.to_s, follow_symlinks: follow_symlinks)
        # Get inode and device using LibC stat
        stat = uninitialized LibC::Stat
        result = if follow_symlinks
                   LibC.stat(path.to_s, pointerof(stat))
                 else
                   LibC.lstat(path.to_s, pointerof(stat))
                 end

        return nil if result != 0

        VFS::FileInfo.from_file_info(
          real_info,
          inode: stat.st_ino.to_u64,
          device: stat.st_dev.to_u64,
          path: path.to_s
        )
      end
    end

    def delete_file(path : Path | String) : Nil
      File.delete(path)
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      File.rename(old_path, new_path)
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      File.chmod(path, permissions)
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      File.chown(path, uid, gid)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      File.utime(atime, mtime, path)
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      File.link(old_path, new_path)
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      File.symlink(old_path, new_path)
    end

    def readlink(path : Path | String) : String
      File.readlink(path)
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      Dir.mkdir(path, mode.value.to_i32)
    end

    def rmdir(path : Path | String) : Nil
      Dir.delete(path)
    end

    def entries(path : Path | String) : Array(String)
      Dir.entries(path)
    end

    def temp_directory : String
      Dir.tempdir
    end

    # === PIPE AND SYNC ===

    # Create a pipe for inter-process communication
    def pipe(read_blocking = false, write_blocking = false) : Tuple(VirtualFile, VirtualFile)
      read_io, write_io = ::File.pipe(read_blocking: read_blocking, write_blocking: write_blocking)
      # Wrap in VirtualFile - use special path indicators
      read_file = VirtualFile.new("<pipe:read>", read_io, nil)
      write_file = VirtualFile.new("<pipe:write>", write_io, nil)
      {read_file, write_file}
    end

    # Flush file data and metadata to disk
    def fsync(path : Path | String, handle : IO, flush_metadata = true) : Nil
      if handle.is_a?(File)
        handle.fsync(flush_metadata)
      else
        raise NotImplementedError.new("fsync requires a real File handle")
      end
    end

    # === PERMISSION CHECKS (override for accurate system checks) ===

    def executable?(path : Path | String) : Bool
      File::Info.executable?(path.to_s)
    end

    def readable?(path : Path | String) : Bool
      File::Info.readable?(path.to_s)
    end

    def writable?(path : Path | String) : Bool
      File::Info.writable?(path.to_s)
    end

    # === FILE LOCKING (delegate to real File handle) ===

    def flock_exclusive(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      if handle.is_a?(File)
        handle.flock_exclusive(blocking)
      else
        raise NotImplementedError.new("File locking requires a real File handle")
      end
    end

    def flock_shared(path : Path | String, handle : IO, blocking : Bool = true) : Nil
      if handle.is_a?(File)
        handle.flock_shared(blocking)
      else
        raise NotImplementedError.new("File locking requires a real File handle")
      end
    end

    def flock_unlock(path : Path | String, handle : IO) : Nil
      if handle.is_a?(File)
        handle.flock_unlock
      else
        raise NotImplementedError.new("File locking requires a real File handle")
      end
    end

    # === CAPABILITY OVERRIDES ===
    # LocalProvider has full support for all operations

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

    # Default implementations inherited from Provider work automatically!
    # CWD is managed by FileSystem, not here.
  end
end
