require "sync/rw_lock"

module VFS
  # :nodoc:
  # Counts the bytes held by the files of one `MemoryProvider` against its quotas.
  class MemoryUsage
    getter max_file_size : Int64?
    getter max_total_bytes : Int64?

    def initialize(@max_file_size : Int64?, @max_total_bytes : Int64?)
      @total = Atomic(Int64).new(0_i64)
    end

    def total : Int64
      @total.get
    end

    # Accounts for a file changing its size, raising if a quota forbids it.
    def resize(from : Int64, to : Int64) : Nil
      return release(from - to) if to <= from
      if (max = @max_file_size) && to > max
        raise IO::Error.from_os_error("File size quota exceeded (max #{max} bytes)", Errno::EFBIG)
      end
      raise IO::Error.from_os_error("File too large", Errno::EFBIG) if to > Int32::MAX
      total = @total.get
      loop do
        if (max = @max_total_bytes) && total + to - from > max
          raise IO::Error.from_os_error("Memory filesystem total size quota exceeded (max #{max} bytes)", Errno::ENOSPC)
        end
        total, changed = @total.compare_and_set(total, total + to - from)
        return if changed
      end
    end

    def release(bytes : Int64) : Nil
      @total.sub(bytes)
    end
  end

  # :nodoc:
  # Content and attributes of one file, independent of its names.
  #
  # Every name and every open handle holds a reference. The content lives, and
  # counts against the quotas, until the last one is gone.
  class MemoryNode
    getter inode : UInt64

    @content = Bytes.empty # Capacity; everything past @size is zero.
    @size = 0

    # The new node has one reference, which belongs to its first name.
    def initialize(@inode : UInt64, @usage : MemoryUsage)
      @lock = Sync::RWLock.new
      @references = Atomic(Int32).new(1)
      @permissions = File::Permissions.new(0o644)
      @modified = Time.utc
    end

    # Adds a reference. The caller must make sure that there still is another.
    def retain : Nil
      @references.add(1)
    end

    # Drops a reference. Takes no locks, so that finalizers can call it.
    def release : Nil
      return unless @references.sub(1) == 1
      @usage.release(@size.to_i64)
      @content = Bytes.empty
      @size = 0
    end

    def size : Int64
      @lock.read { @size.to_i64 }
    end

    def read(slice : Bytes, position : Int64) : Int32
      @lock.read do
        next 0 if position >= @size
        count = Math.min(slice.size, @size - position.to_i32)
        slice.copy_from(@content[position, count])
        count
      end
    end

    # Writes at *position*, or at the end if it is nil. A gap between the end
    # and *position* is filled with zeros. Returns the position after the data.
    def write(slice : Bytes, position : Int64?) : Int64
      @lock.write do
        start = position || @size.to_i64
        next start if slice.empty?
        raise IO::Error.from_os_error("File too large", Errno::EFBIG) if start > Int32::MAX
        finish = start + slice.size
        resize(finish) if finish > @size
        slice.copy_to(@content[start, slice.size])
        @modified = Time.utc
        finish
      end
    end

    def truncate(size : Int64) : Nil
      @lock.write do
        resize(size)
        @modified = Time.utc
      end
    end

    def permissions=(permissions : File::Permissions)
      @lock.write { @permissions = permissions }
    end

    def modified=(time : Time)
      @lock.write { @modified = time }
    end

    def info(path : String) : FileInfo
      @lock.read do
        FileInfo.new(
          type: File::Type::File,
          permissions: @permissions,
          size: @size.to_i64,
          modification_time: @modified,
          inode: @inode,
          device: 0_u64,
          path: path
        )
      end
    end

    private def resize(size : Int64) : Nil
      @usage.resize(@size.to_i64, size)
      if size > @content.size
        reallocate(Math.max(size, Math.min(@content.size.to_i64 * 2, Int32::MAX.to_i64)))
      elsif size < @content.size // 4
        @size = Math.min(@size, size.to_i32)
        reallocate(size)
      elsif size < @size
        @content[size, @size - size].fill(0_u8)
      end
      @size = size.to_i32
    end

    private def reallocate(capacity : Int64) : Nil
      content = Bytes.new(capacity)
      content.copy_from(@content[0, @size])
      @content = content
    end
  end
end
