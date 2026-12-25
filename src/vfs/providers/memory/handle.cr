require "./node"

module VFS
  # :nodoc:
  # An open file of a `MemoryProvider`.
  #
  # Operates on the shared `MemoryNode` directly, so all handles of a file see
  # each other's changes at once, and keep working when the file is renamed or
  # deleted. The path is only what the file was opened as.
  class MemoryHandle < IO
    getter path : String

    private PEEK_BYTES = 1024

    @position = 0_i64
    @peeked : Bytes?

    # Takes over one reference to *node*.
    def initialize(@node : MemoryNode, @path : String, mode : OpenMode)
      @closed = Atomic(Bool).new(false)
      @writable = mode.write?
      @append = mode.append?
      @position = @node.size if @append
    end

    def finalize
      close
    end

    def read(slice : Bytes) : Int32
      check_open
      count = @node.read(slice, @position)
      @position += count
      count
    end

    # A copy of the next bytes, which lets `IO#gets` and others work in chunks.
    def peek : Bytes
      check_open
      buffer = @peeked ||= Bytes.new(PEEK_BYTES)
      buffer[0, @node.read(buffer, @position)]
    end

    def write(slice : Bytes) : Nil
      check_writable
      @position = @node.write(slice, @append ? nil : @position)
    end

    def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Nil
      check_open
      base = case whence
             in .set?     then 0_i64
             in .current? then @position
             in .end?     then @node.size
             end
      self.pos = base + offset
    end

    def pos : Int64
      check_open
      @position
    end

    def pos=(value : Int) : Int
      check_open
      raise ArgumentError.new("Negative pos") if value < 0
      @position = value.to_i64
      value
    end

    def tell : Int64
      pos
    end

    def rewind : Nil
      self.pos = 0
    end

    # Current size of the file.
    def size : Int64
      check_open
      @node.size
    end

    # Current attributes of the file, which may have no name any more.
    def info(path : String = @path) : FileInfo
      check_open
      @node.info(path)
    end

    def truncate(size : Int = 0) : Nil
      check_writable
      raise ArgumentError.new("Negative truncate size") if size < 0
      @node.truncate(size.to_i64)
    end

    # Changes are visible as soon as they are written.
    def flush : Nil
      check_open
    end

    def close : Nil
      @node.release unless @closed.swap(true)
    end

    def closed? : Bool
      @closed.get
    end

    private def check_writable : Nil
      check_open
      raise IO::Error.new("Read-only stream") unless @writable
    end
  end
end
