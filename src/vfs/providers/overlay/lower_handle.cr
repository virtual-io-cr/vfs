require "sync/rw_lock"

module VFS
  # :nodoc:
  # A file opened for reading from the lower layer of an `OverlayProvider`.
  #
  # When the file is copied to the upper layer, the overlay moves its open
  # handles there, so that they see what is written from then on.
  class LowerHandle < IO
    def initialize(@io : IO, @path : String)
      @lock = Sync::RWLock.new
    end

    # Continues at the same position in *io*, or leaves *io* closed if this
    # handle is closed already.
    def move(io : IO) : Nil
      @lock.write do
        next io.close if @io.closed?
        io.seek(@io.pos)
        @io.close
        @io = io
      end
    end

    def read(slice : Bytes) : Int32
      @lock.write { @io.read(slice) }
    end

    def peek : Bytes?
      @lock.write { @io.peek }
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("Read-only stream")
    end

    def truncate(size : Int = 0) : Nil
      raise IO::Error.new("Read-only stream")
    end

    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      @lock.write { @io.seek(offset, whence) }
    end

    def pos : Int64
      @lock.write { @io.pos.to_i64 }
    end

    def pos=(value : Int) : Int
      @lock.write { @io.pos = value }
      value
    end

    def tell : Int64
      pos
    end

    def rewind : Nil
      self.pos = 0
    end

    # Attributes of the file, or nil if the layer it is in can only tell by path.
    def info? : FileInfo?
      @lock.write { FileInfo.of_handle?(@io, @path) }
    end

    def flush : Nil
    end

    def close : Nil
      @lock.write { @io.close }
    end

    def closed? : Bool
      @lock.read { @io.closed? }
    end
  end
end
