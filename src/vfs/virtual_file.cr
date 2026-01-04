module VFS
  # VirtualFile wraps an IO handle from a provider and provides File instance methods.
  # Inherits from IO so it can be used anywhere a File can be used.
  class VirtualFile < IO
    @handle : IO
    @path : String
    @file_proxy : FileProxy

    def initialize(@path : String, @handle : IO, @file_proxy : FileProxy)
    end

    getter path : String

    # === IO DELEGATION ===

    @[Logit::Log(log_args: false, log_return: false)]
    def read(slice : Bytes) : Int32
      @handle.read(slice)
    end

    @[Logit::Log(log_args: false, log_return: false)]
    def write(slice : Bytes) : Nil
      @handle.write(slice)
    end

    @[Logit::Log(log_return: false)]
    def close : Nil
      @handle.close
    end

    def closed? : Bool
      @handle.closed?
    end

    @[Logit::Log(log_return: false)]
    def flush : Nil
      @handle.flush
    end

    # Seek operations
    @[Logit::Log(log_return: false)]
    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      @handle.seek(offset, whence)
    end

    def pos : Int64
      @handle.pos.to_i64
    end

    def pos=(value : Int64) : Int64
      @handle.pos = value
      value
    end

    def tell : Int64
      @handle.tell.to_i64
    end

    @[Logit::Log(log_return: false)]
    def rewind : Nil
      @handle.rewind
    end

    # === FILE-SPECIFIC METHODS ===

    @[Logit::Log(log_return: false)]
    def size : Int64
      @file_proxy.size(@path)
    end

    @[Logit::Log(log_return: false)]
    def truncate(size : Int = 0) : Nil
      if @handle.responds_to?(:truncate)
        @handle.as(File).truncate(size)
      else
        raise NotImplementedError.new("truncate not supported by this provider")
      end
    end

    @[Logit::Log(log_return: false)]
    def info : VFS::FileInfo
      @file_proxy.info(@path)
    end

    # === FILESYSTEM-MODIFYING INSTANCE METHODS ===

    @[Logit::Log(log_return: false)]
    def delete : Nil
      close unless closed?
      @file_proxy.delete(@path)
    end

    @[Logit::Log(log_return: false)]
    def rename(new_path : Path | String) : String
      @file_proxy.rename(@path, new_path)
      @path = new_path.to_s
      @path
    end

    @[Logit::Log(log_return: false)]
    def chmod(permissions : File::Permissions | Int) : Nil
      perms = permissions.is_a?(Int) ? File::Permissions.new(permissions) : permissions
      @file_proxy.chmod(@path, perms)
    end

    @[Logit::Log(log_return: false)]
    def chown(uid : Int = -1, gid : Int = -1) : Nil
      @file_proxy.chown(@path, uid, gid)
    end

    @[Logit::Log(log_return: false)]
    def touch(time : Time = Time.utc) : Nil
      @file_proxy.touch(@path, time)
    end

    @[Logit::Log(log_return: false)]
    def utime(atime : Time, mtime : Time) : Nil
      @file_proxy.utime(atime, mtime, @path)
    end

    def inspect(io : IO) : Nil
      io << "#<VFS::VirtualFile:" << @path
      io << " (closed)" if closed?
      io << '>'
    end

    def to_s(io : IO) : Nil
      io << "#<VFS::VirtualFile:" << @path
      io << " (closed)" if closed?
      io << '>'
    end

    def pretty_print(pp : PrettyPrint) : Nil
      pp.text("#<VFS::VirtualFile:")
      pp.text(@path)
      pp.text(" (closed)") if closed?
      pp.text(">")
    end

    # Read a section of the file at a specific offset
    @[Logit::Log(log_return: false)]
    def read_at(offset : Int, bytesize : Int, &)
      original_pos = pos
      begin
        seek(offset, IO::Seek::Set)
        yield self
      ensure
        seek(original_pos, IO::Seek::Set)
      end
    end

    # Flush file data and metadata to disk
    # Only supported by providers with real file handles (LocalProvider)
    @[Logit::Log(log_return: false)]
    def fsync(flush_metadata = true) : Nil
      @file_proxy.fsync(@path, @handle, flush_metadata)
    end

    # File locking - delegates to provider (raises NotImplementedError by default)
    @[Logit::Log(log_return: false)]
    def flock_exclusive(blocking : Bool = true) : Nil
      @file_proxy.flock_exclusive(@path, @handle, blocking)
    end

    @[Logit::Log(log_return: false)]
    def flock_shared(blocking : Bool = true) : Nil
      @file_proxy.flock_shared(@path, @handle, blocking)
    end

    @[Logit::Log(log_return: false)]
    def flock_unlock : Nil
      @file_proxy.flock_unlock(@path, @handle)
    end
  end
end
