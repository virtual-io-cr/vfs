module VFS
  # Wraps a provider-returned `IO` handle with `File`-compatible instance methods.
  #
  # Inherits from `IO`, so it can be passed anywhere Crystal expects an `IO` or
  # `File`. Note that `#read(slice : Bytes)` follows standard `IO` semantics.
  #
  # ```
  # vfs = VFS.memory
  # vfs.file.open("/demo.txt", "w") { |f| f.puts "hello world" }
  #
  # vfs.file.open("/demo.txt", "r") do |f|
  #   buf = Bytes.new(5)
  #   n = f.read(buf)
  #   String.new(buf[0, n]) # => "hello"
  # end
  # ```
  class VirtualFile < IO
    @handle : IO
    @path : String
    @file_proxy : FileProxy

    # Creates a `VirtualFile` wrapping `handle` for `path`.
    def initialize(@path : String, @handle : IO, @file_proxy : FileProxy)
    end

    # Normalized virtual path of this file.
    getter path : String

    # === IO DELEGATION ===

    # Reads up to `slice.size` bytes into `slice`, returning the byte count read.
    def read(slice : Bytes) : Int32
      @handle.read(slice)
    end

    # Writes all bytes from `slice` to the underlying handle.
    def write(slice : Bytes) : Nil
      @handle.write(slice)
    end

    # Closes the underlying handle.
    @[Logit::Log(log_return: false)]
    def close : Nil
      @handle.close
    end

    # Returns `true` if the underlying handle is closed.
    def closed? : Bool
      @handle.closed?
    end

    # Flushes buffered writes to the underlying provider.
    @[Logit::Log(log_return: false)]
    def flush : Nil
      @handle.flush
    end

    # Moves the read/write cursor to `offset` relative to `whence`.
    @[Logit::Log(log_return: false)]
    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      @handle.seek(offset, whence)
    end

    # Returns the current byte offset in the stream.
    def pos : Int64
      @handle.pos.to_i64
    end

    # Sets the current byte offset in the stream.
    def pos=(value : Int64) : Int64
      @handle.pos = value
      value
    end

    # Alias for `#pos`.
    def tell : Int64
      @handle.tell.to_i64
    end

    # Resets the cursor to the beginning of the stream.
    @[Logit::Log(log_return: false)]
    def rewind : Nil
      @handle.rewind
    end

    # === FILE-SPECIFIC METHODS ===

    # Returns the current byte size of this file. Like `#info`, this works for a
    # file that was renamed or deleted since, if the provider's handles do.
    @[Logit::Log(log_return: false)]
    def size : Int64
      info.size
    end

    # Truncates or zero-extends the file to `size` bytes.
    # Raises `NotImplementedError` if the provider handle does not support truncation.
    @[Logit::Log(log_return: false)]
    def truncate(size : Int = 0) : Nil
      handle = @handle
      if handle.responds_to?(:truncate)
        handle.truncate(size)
      else
        raise NotImplementedError.new("truncate not supported by this provider")
      end
    end

    # Returns `VFS::FileInfo` metadata for this file. Providers whose handles do
    # not refer to the file itself look it up by path.
    @[Logit::Log(log_return: false)]
    def info : VFS::FileInfo
      FileInfo.of_handle?(@handle, @path) || @file_proxy.info(@path)
    end

    # === FILESYSTEM-MODIFYING INSTANCE METHODS ===

    # Closes this handle (if open) and deletes the file from the filesystem.
    @[Logit::Log(log_return: false)]
    def delete : Nil
      close unless closed?
      @file_proxy.delete(@path)
    end

    # Renames this file to `new_path` and updates `#path`.
    @[Logit::Log(log_return: false)]
    def rename(new_path : Path | String) : String
      @file_proxy.rename(@path, new_path)
      @path = new_path.to_s
      @path
    end

    # Updates permissions on this file.
    @[Logit::Log(log_return: false)]
    def chmod(permissions : File::Permissions | Int) : Nil
      perms = permissions.is_a?(Int) ? File::Permissions.new(permissions) : permissions
      @file_proxy.chmod(@path, perms)
    end

    # Updates owner (`uid`) and group (`gid`) on this file.
    @[Logit::Log(log_return: false)]
    def chown(uid : Int = -1, gid : Int = -1) : Nil
      @file_proxy.chown(@path, uid, gid)
    end

    # Updates access and modification timestamps on this file to `time`.
    @[Logit::Log(log_return: false)]
    def touch(time : Time = Time.utc) : Nil
      @file_proxy.touch(@path, time)
    end

    # Sets access (`atime`) and modification (`mtime`) timestamps on this file.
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

    # Temporarily seeks to `offset`, yields `self`, and restores the original
    # stream position when the block exits.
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

    # Flushes file data (and optionally metadata) to disk.
    # Only supported by `LocalProvider`; raises `NotImplementedError` otherwise.
    @[Logit::Log(log_return: false)]
    def fsync(flush_metadata = true) : Nil
      @file_proxy.fsync(@path, @handle, flush_metadata)
    end

    # Acquires an exclusive advisory lock on this file handle.
    # Raises `NotImplementedError` on providers without locking support.
    @[Logit::Log(log_return: false)]
    def flock_exclusive(blocking : Bool = true) : Nil
      @file_proxy.flock_exclusive(@path, @handle, blocking)
    end

    # Acquires a shared advisory lock on this file handle.
    # Raises `NotImplementedError` on providers without locking support.
    @[Logit::Log(log_return: false)]
    def flock_shared(blocking : Bool = true) : Nil
      @file_proxy.flock_shared(@path, @handle, blocking)
    end

    # Releases an advisory lock held on this file handle.
    @[Logit::Log(log_return: false)]
    def flock_unlock : Nil
      @file_proxy.flock_unlock(@path, @handle)
    end
  end
end
