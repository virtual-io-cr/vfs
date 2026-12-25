module VFS
  # :nodoc:
  # A parsed `File.open` mode string, including the `x` (exclusive) modes.
  struct OpenMode
    getter? read : Bool
    getter? write : Bool
    getter? append : Bool
    getter? create : Bool
    getter? truncate : Bool
    getter? exclusive : Bool

    def self.parse(mode : String) : OpenMode
      case mode
      when "r", "rb"          then new(read: true)
      when "r+", "r+b", "rb+" then new(read: true, write: true)
      when "w", "wb"          then new(write: true, create: true, truncate: true)
      when "w+", "w+b", "wb+" then new(read: true, write: true, create: true, truncate: true)
      when "a", "ab"          then new(write: true, create: true, append: true)
      when "a+", "a+b", "ab+" then new(read: true, write: true, create: true, append: true)
      when "x", "xb"          then new(write: true, create: true, exclusive: true)
      when "x+", "x+b", "xb+" then new(read: true, write: true, create: true, exclusive: true)
      else
        raise ArgumentError.new("Unknown mode: #{mode}")
      end
    end

    def initialize(*, @read = false, @write = false, @append = false, @create = false,
                   @truncate = false, @exclusive = false)
    end

    # Flags for `open(2)`.
    def flags : Int32
      flags = read? ? (write? ? LibC::O_RDWR : LibC::O_RDONLY) : LibC::O_WRONLY
      flags |= LibC::O_CREAT if create?
      flags |= LibC::O_TRUNC if truncate?
      flags |= LibC::O_APPEND if append?
      flags |= LibC::O_EXCL if exclusive?
      flags
    end
  end
end
