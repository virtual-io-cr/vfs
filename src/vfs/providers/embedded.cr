require "compress/gzip"
require "compress/zlib"
require "compress/deflate"
require "./zip"

module VFS
  # Provider for reading embedded assets from the executable binary.
  # Uses post-build binary appending with trailer/offset technique.
  # Read-only - delegates to ZipProvider internally.
  class EmbeddedProvider < Provider
    MAGIC        = "VFSEMBD".to_slice # 7 bytes
    VERSION      = 0x01_u8
    TRAILER_SIZE =      16 # 7 magic + 1 flags + 8 offset (8-byte aligned)

    enum Compression : UInt8
      None    = 0
      Gzip    = 1
      Zlib    = 2
      Deflate = 3
    end

    @zip_provider : ZipProvider

    def initialize
      exe_path = Process.executable_path
      raise "Cannot determine executable path" unless exe_path

      zip_provider : ZipProvider? = nil

      ::File.open(exe_path, "r") do |file|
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

        # Read offset (8 bytes, little-endian)
        offset = file.read_bytes(Int64, IO::ByteFormat::LittleEndian)

        # Read embedded data
        file.seek(offset, IO::Seek::Set)
        data_size = file.size - offset - TRAILER_SIZE
        embedded_data = Bytes.new(data_size)
        file.read_fully(embedded_data)

        # Decompress based on compression method
        zip_io = decompress(embedded_data, compression)
        zip_provider = ZipProvider.new(zip_io, readonly: true)
      end

      # Must be set at this point, or an exception was raised above
      @zip_provider = zip_provider || raise "Failed to initialize embedded provider"
    end

    private def decompress(data : Bytes, compression : Compression) : IO
      case compression
      when .none?
        IO::Memory.new(data)
      when .gzip?
        io = IO::Memory.new
        Compress::Gzip::Reader.open(IO::Memory.new(data)) { |gzip_reader| IO.copy(gzip_reader, io) }
        io.rewind
        io
      when .zlib?
        io = IO::Memory.new
        Compress::Zlib::Reader.open(IO::Memory.new(data)) { |zlib_reader| IO.copy(zlib_reader, io) }
        io.rewind
        io
      when .deflate?
        io = IO::Memory.new
        Compress::Deflate::Reader.open(IO::Memory.new(data)) { |deflate_reader| IO.copy(deflate_reader, io) }
        io.rewind
        io
      else
        raise "Unknown compression method: #{compression}"
      end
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
    # EmbeddedProvider is always read-only
    # Delegates other capabilities to underlying zip provider

    def readonly? : Bool
      true
    end

    def supports_permissions? : Bool
      @zip_provider.supports_permissions?
    end
  end
end
