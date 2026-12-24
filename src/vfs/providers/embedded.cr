require "compress/gzip"
require "compress/zlib"
require "compress/deflate"
require "./zip"

module VFS
  # Read-only provider for assets embedded into the running executable binary
  # using the `vfs-embed` CLI tool or `VFS::Embed.embed`.
  #
  # Reads a 16-byte trailer from the end of `Process.executable_path`,
  # decompresses the embedded ZIP payload, and delegates to `ZipProvider`.
  #
  # ```
  # vfs = VFS.embedded
  # html = vfs.file.read("/index.html")
  # ```
  class EmbeddedProvider < Provider
    # :nodoc:
    MAGIC = "VFSEMBD".to_slice # 7 bytes

    # :nodoc:
    VERSION = 0x01_u8

    # :nodoc:
    TRAILER_SIZE = 16 # 7 magic + 1 flags + 8 offset (8-byte aligned)

    # Compression algorithm encoded in the embedded binary trailer.
    enum Compression : UInt8
      None    = 0
      Gzip    = 1
      Zlib    = 2
      Deflate = 3
    end

    @zip_provider : ZipProvider

    # Loads embedded assets from the current executable binary, enforcing
    # optional `max_file_size` and `max_total_bytes` bounds during decompression.
    def initialize(max_file_size : Int64? = nil, max_total_bytes : Int64? = nil)
      exe_path = Process.executable_path
      raise "Cannot determine executable path" unless exe_path

      zip_provider : ZipProvider? = nil

      ::File.open(exe_path, "r") do |file|
        file_size = file.size
        if file_size < TRAILER_SIZE
          raise "No embedded data found (binary smaller than trailer)"
        end

        # Read 16-byte trailer from end of file
        file.seek(-TRAILER_SIZE, IO::Seek::End)

        # Read and validate magic (7 bytes)
        magic = Bytes.new(7)
        file.read_fully(magic)
        unless magic == MAGIC
          raise "No embedded data found (invalid magic)"
        end

        # Read flags byte (upper nibble = version, lower nibble = compression)
        flags = file.read_byte || raise "Unexpected EOF reading embedded data"
        version = flags >> 4
        compression = Compression.new(flags & 0x0F)

        unless version == VERSION
          raise "Unsupported embedded version: #{version}"
        end

        # Read offset (8 bytes, little-endian) and validate bounds before allocating
        offset = file.read_bytes(Int64, IO::ByteFormat::LittleEndian)
        max_offset = file_size - TRAILER_SIZE
        if offset < 0 || offset > max_offset
          raise IO::Error.new("Invalid embedded data offset: #{offset} (file size: #{file_size})")
        end

        data_size = max_offset - offset
        if max_total_bytes && data_size > max_total_bytes
          raise IO::Error.new("Embedded data exceeds max_total_bytes (#{max_total_bytes} bytes)")
        end

        file.seek(offset, IO::Seek::Set)
        embedded_data = Bytes.new(data_size)
        file.read_fully(embedded_data)

        # Decompress with bounded size check
        zip_io = decompress(embedded_data, compression, max_total_bytes || max_file_size)
        zip_provider = ZipProvider.new(
          zip_io,
          readonly: true,
          max_file_size: max_file_size,
          max_total_bytes: max_total_bytes,
        )
      end

      @zip_provider = zip_provider || raise "Failed to initialize embedded provider"
    end

    private def decompress(data : Bytes, compression : Compression, max_size : Int64?) : IO
      case compression
      when .none?
        if max_size && data.size.to_i64 > max_size
          raise IO::Error.new("Embedded data exceeds max size (#{max_size} bytes)")
        end
        IO::Memory.new(data)
      when .gzip?
        io = IO::Memory.new
        Compress::Gzip::Reader.open(IO::Memory.new(data)) { |reader| copy_bounded(reader, io, max_size) }
        io.rewind
        io
      when .zlib?
        io = IO::Memory.new
        Compress::Zlib::Reader.open(IO::Memory.new(data)) { |reader| copy_bounded(reader, io, max_size) }
        io.rewind
        io
      when .deflate?
        io = IO::Memory.new
        Compress::Deflate::Reader.open(IO::Memory.new(data)) { |reader| copy_bounded(reader, io, max_size) }
        io.rewind
        io
      else
        raise "Unknown compression method: #{compression}"
      end
    end

    private def copy_bounded(src : IO, dst : IO, limit : Int64?) : Int64
      buf = Bytes.new(8192)
      total = 0_i64
      loop do
        n = src.read(buf)
        break if n == 0
        total += n
        if limit && total > limit
          raise IO::Error.new("Embedded decompression exceeded max size (#{limit} bytes)")
        end
        dst.write(buf[0, n])
      end
      total
    end

    # Delegate all operations to zip_provider
    def open(path : Path | String, mode : String) : IO
      @zip_provider.open(path, mode)
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      @zip_provider.info(path, follow_symlinks)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      @zip_provider.info?(path, follow_symlinks)
    end

    def delete_file(path : Path | String) : Nil
      @zip_provider.delete_file(path)
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      @zip_provider.rename(old_path, new_path)
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      @zip_provider.chmod(path, permissions)
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      @zip_provider.chown(path, uid, gid)
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      @zip_provider.utime(path, atime, mtime)
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      @zip_provider.link(old_path, new_path)
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      @zip_provider.symlink(old_path, new_path)
    end

    def readlink(path : Path | String) : String
      @zip_provider.readlink(path)
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      @zip_provider.mkdir(path, mode)
    end

    def rmdir(path : Path | String) : Nil
      @zip_provider.rmdir(path)
    end

    def entries(path : Path | String) : Array(String)
      @zip_provider.entries(path)
    end

    def temp_directory : String
      @zip_provider.temp_directory
    end

    # === CAPABILITY OVERRIDES ===

    def readonly? : Bool
      true
    end

    def supports_permissions? : Bool
      @zip_provider.supports_permissions?
    end
  end
end
