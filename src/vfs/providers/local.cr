module VFS
  # Local filesystem provider wrapping Crystal's built-in `::File` and `::Dir`.
  #
  # Optionally accepts a `root` directory to enforce a sandbox jail that blocks
  # `..` path traversal, null bytes, and symlink escapes outside `root`.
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
    # Canonicalized root jail directory, or `nil` if unrestricted.
    getter root : String?

    # Creates a `LocalProvider`. When `root` is provided, it must be an existing
    # directory; all paths are resolved and verified within its canonical path.
    def initialize(root : String? = nil)
      if root
        validate_no_null_bytes!(root)
        canonical = ::File.realpath(root)
        raise File::Error.new("Root path is not a directory", file: root) unless ::File.directory?(canonical)
        @root = canonical
      else
        @root = nil
      end
    end

    # === PRIMITIVES (delegate to File/Dir) ===

    def open(path : Path | String, mode : String) : IO
      resolved = resolve_path(path, follow_final_symlink: true)
      ::File.new(resolved, mode)
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      resolved = resolve_path(path, follow_final_symlink: follow_symlinks)
      real_info = ::File.info(resolved, follow_symlinks: follow_symlinks)

      stat = uninitialized LibC::Stat
      result = if follow_symlinks
                 LibC.stat(resolved, pointerof(stat))
               else
                 LibC.lstat(resolved, pointerof(stat))
               end

      inode = result == 0 ? stat.st_ino.to_u64 : nil
      device = result == 0 ? stat.st_dev.to_u64 : nil

      VFS::FileInfo.from_file_info(
        real_info,
        inode: inode,
        device: device,
        path: path.to_s
      )
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      resolved = resolve_path(path, follow_final_symlink: follow_symlinks)

      if real_info = ::File.info?(resolved, follow_symlinks: follow_symlinks)
        stat = uninitialized LibC::Stat
        result = if follow_symlinks
                   LibC.stat(resolved, pointerof(stat))
                 else
                   LibC.lstat(resolved, pointerof(stat))
                 end

        return if result != 0

        VFS::FileInfo.from_file_info(
          real_info,
          inode: stat.st_ino.to_u64,
          device: stat.st_dev.to_u64,
          path: path.to_s
        )
      end
    end

    def delete_file(path : Path | String) : Nil
      resolved = resolve_path(path, follow_final_symlink: false)
      ::File.delete(resolved)
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      resolved_old = resolve_path(old_path, follow_final_symlink: false)
      resolved_new = resolve_path(new_path, follow_final_symlink: false)
      ::File.rename(resolved_old, resolved_new)
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      resolved = resolve_path(path, follow_final_symlink: true)
      ::File.chmod(resolved, permissions)
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      resolved = resolve_path(path, follow_final_symlink: true)
      ::File.chown(resolved, uid, gid)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      resolved = resolve_path(path, follow_final_symlink: true)
      ::File.utime(atime, mtime, resolved)
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      resolved_old = resolve_path(old_path, follow_final_symlink: true)
      resolved_new = resolve_path(new_path, follow_final_symlink: false)
      ::File.link(resolved_old, resolved_new)
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      target_str = old_path.to_s
      validate_no_null_bytes!(target_str)
      resolved_new = resolve_path(new_path, follow_final_symlink: false)

      if root = @root
        validate_symlink_target_in_root!(target_str, resolved_new, root)
      end

      ::File.symlink(target_str, resolved_new)
    end

    def readlink(path : Path | String) : String
      resolved = resolve_path(path, follow_final_symlink: false)
      ::File.readlink(resolved)
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      resolved = resolve_path(path, follow_final_symlink: false)
      ::Dir.mkdir(resolved, mode.value.to_i32)
    end

    def rmdir(path : Path | String) : Nil
      resolved = resolve_path(path, follow_final_symlink: false)
      ::Dir.delete(resolved)
    end

    def entries(path : Path | String) : Array(String)
      resolved = resolve_path(path, follow_final_symlink: true)
      ::Dir.entries(resolved)
    end

    def temp_directory : String
      if root = @root
        tmp = ::File.join(root, "tmp")
        ::Dir.mkdir_p(tmp) unless ::Dir.exists?(tmp)
        "/tmp"
      else
        ::Dir.tempdir
      end
    end

    # Delegate tempfile creation to Crystal's File.tempfile (respecting root jail)
    def tempfile(prefix : String? = nil, suffix : String? = nil, *, dir : String? = nil, encoding = nil, invalid = nil) : IO
      dir ||= temp_directory
      resolved_dir = resolve_path(dir, follow_final_symlink: true)
      ::Dir.mkdir_p(resolved_dir) if @root && !::Dir.exists?(resolved_dir)
      ::File.tempfile(prefix, suffix, dir: resolved_dir, encoding: encoding, invalid: invalid)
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
      resolved = resolve_path(path, follow_final_symlink: true)
      ::File::Info.executable?(resolved)
    end

    def readable?(path : Path | String) : Bool
      resolved = resolve_path(path, follow_final_symlink: true)
      ::File::Info.readable?(resolved)
    end

    def writable?(path : Path | String) : Bool
      resolved = resolve_path(path, follow_final_symlink: true)
      ::File::Info.writable?(resolved)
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

    # === ROOT JAIL & PATH VALIDATION HELPERS ===

    private def validate_no_null_bytes!(path : String) : Nil
      raise ArgumentError.new("Path contains null byte") if path.includes?('\0')
    end

    private def inside_root?(real_path : String, root : String) : Bool
      real_path == root || real_path.starts_with?("#{root}/")
    end

    private def resolve_path(path : Path | String, *, follow_final_symlink : Bool = true) : String
      str = path.to_s
      validate_no_null_bytes!(str)

      root = @root
      return str unless root

      # Lexically normalize against virtual root, rejecting any ".." escape above root
      parts = [] of String
      str.split('/').each do |seg|
        next if seg.empty? || seg == "."
        if seg == ".."
          if parts.empty?
            raise File::AccessDeniedError.new("Path escapes root jail", file: str)
          end
          parts.pop
        else
          parts << seg
        end
      end

      candidate = parts.empty? ? root : ::File.join(root, parts.join('/'))

      if follow_final_symlink
        if ::File.info?(candidate, follow_symlinks: false)
          begin
            real = ::File.realpath(candidate)
            unless inside_root?(real, root)
              raise File::AccessDeniedError.new("Path escapes root jail via symlink", file: str)
            end
            real
          rescue File::NotFoundError
            # Broken symlink at candidate: verify parent and symlink target stay in root
            verify_ancestors_in_root!(::File.dirname(candidate), root, str)
            if ::File.symlink?(candidate)
              target = ::File.readlink(candidate)
              validate_symlink_target_in_root!(target, candidate, root)
            end
            candidate
          end
        else
          verify_ancestors_in_root!(::File.dirname(candidate), root, str)
          candidate
        end
      else
        if candidate != root
          verify_ancestors_in_root!(::File.dirname(candidate), root, str)
        end
        candidate
      end
    end

    private def verify_ancestors_in_root!(start_path : String, root : String, original : String) : Nil
      cur = start_path
      loop do
        if ::File.info?(cur, follow_symlinks: false)
          begin
            real = ::File.realpath(cur)
            unless inside_root?(real, root)
              raise File::AccessDeniedError.new("Path escapes root jail via symlink", file: original)
            end
            return
          rescue File::NotFoundError
            if ::File.symlink?(cur)
              target = ::File.readlink(cur)
              validate_symlink_target_in_root!(target, cur, root)
            end
          end
        end

        return if cur == root
        parent = ::File.dirname(cur)
        break if parent == cur
        cur = parent
      end
    end

    private def validate_symlink_target_in_root!(target : String, link_path : String, root : String) : Nil
      validate_no_null_bytes!(target)

      if target.starts_with?('/')
        normalized = Path.new(target).normalize.to_s
        unless inside_root?(normalized, root)
          raise File::AccessDeniedError.new("Symlink target escapes root jail", file: target)
        end
        if ::File.info?(normalized, follow_symlinks: false)
          real = begin
            ::File.realpath(normalized)
          rescue File::NotFoundError
            normalized
          end
          unless inside_root?(real, root)
            raise File::AccessDeniedError.new("Symlink target escapes root jail", file: target)
          end
        end
      else
        # Relative target: resolve relative to link_path's parent
        link_dir = ::File.dirname(link_path)
        rel_dir = if link_dir == root
                    ""
                  elsif link_dir.starts_with?("#{root}/")
                    link_dir[(root.bytesize + 1)..]
                  else
                    raise File::AccessDeniedError.new("Symlink location outside root jail", file: link_path)
                  end

        parts = rel_dir.empty? ? [] of String : rel_dir.split('/')
        target.split('/').each do |seg|
          next if seg.empty? || seg == "."
          if seg == ".."
            if parts.empty?
              raise File::AccessDeniedError.new("Symlink target escapes root jail", file: target)
            end
            parts.pop
          else
            parts << seg
          end
        end

        resolved_target = parts.empty? ? root : ::File.join(root, parts.join('/'))
        if ::File.info?(resolved_target, follow_symlinks: false)
          real = begin
            ::File.realpath(resolved_target)
          rescue File::NotFoundError
            resolved_target
          end
          unless inside_root?(real, root)
            raise File::AccessDeniedError.new("Symlink target escapes root jail", file: target)
          end
        end
      end
    end
  end
end
