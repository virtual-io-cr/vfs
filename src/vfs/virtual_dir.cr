module VFS
  # Wraps a directory handle and provides `Dir`-compatible instance methods.
  #
  # Includes `Enumerable(String)` and `Iterable(String)` for entry iteration.
  #
  # ```
  # vfs = VFS.memory
  # vfs.file.write("/a.txt", "")
  # vfs.dir.open("/") do |dir|
  #   dir.children # => ["a.txt"]
  # end
  # ```
  class VirtualDir
    include Enumerable(String)
    include Iterable(String)

    @path : String
    @dir_proxy : DirProxy
    @entries : Array(String)?
    @pos : Int32 = 0
    @closed : Bool = false

    # Creates a new `VirtualDir` handle for `path` backed by `dir_proxy`.
    def initialize(@path : String, @dir_proxy : DirProxy)
    end

    # Returns the directory path this handle was opened on.
    getter path : String

    # Get all entries (cached)
    @[Logit::Log(log_return: false)]
    def entries : Array(String)
      check_open
      @entries ||= @dir_proxy.entries(@path)
    end

    # Get entries without "." and ".."
    @[Logit::Log(log_return: false)]
    def children : Array(String)
      check_open
      @dir_proxy.children(@path)
    end

    # Read next entry
    def read : String?
      check_open
      ents = entries
      return if @pos >= ents.size
      entry = ents[@pos]
      @pos += 1
      entry
    end

    # Reset position to beginning
    def rewind : self
      check_open
      @pos = 0
      self
    end

    # Get current position in directory stream
    def pos : Int32
      @pos
    end

    # Set position in directory stream
    def pos=(value : Int32) : Int32
      check_open
      @pos = value.clamp(0, entries.size)
      @pos
    end

    # Alias for pos (matches Crystal Dir API)
    def tell : Int32
      @pos
    end

    # Close the directory (no-op for VFS, but matches Dir API)
    def close : Nil
      @closed = true
    end

    # Check if directory is closed
    def closed? : Bool
      @closed
    end

    # Get directory metadata
    def info : VFS::FileInfo
      @dir_proxy.info(@path)
    end

    # Iterate over all entries
    def each(& : String ->) : Nil
      entries.each { |entry| yield entry }
    end

    # Return iterator for entries
    def each : Iterator(String)
      entries.each
    end

    # Iterate over children (without "." and "..")
    def each_child(& : String ->) : Nil
      children.each { |entry| yield entry }
    end

    # Return iterator for children
    def each_child : Iterator(String)
      children.each
    end

    def inspect(io : IO) : Nil
      io << "#<VFS::VirtualDir:" << @path << '>'
    end

    def to_s(io : IO) : Nil
      io << "#<VFS::VirtualDir:" << @path << '>'
    end

    def pretty_print(pp : PrettyPrint) : Nil
      pp.text("#<VFS::VirtualDir:")
      pp.text(@path)
      pp.text(" (closed)") if closed?
      pp.text(">")
    end

    private def check_open : Nil
      raise IO::Error.new("Closed directory") if @closed
    end
  end
end
