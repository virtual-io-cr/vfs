require "compress/zip"
require "compress/gzip"
require "compress/zlib"
require "compress/deflate"

module VFS
  # Post-build asset embedding API used by the `vfs-embed` CLI tool and read at
  # runtime by `VFS::EmbeddedProvider`.
  #
  # ```
  # result = VFS::Embed.embed("./myapp", "./assets", VFS::Embed::Compression::Gzip)
  # puts "Embedded #{result[:file_count]} files (#{result[:compressed_size]} bytes)"
  # ```
  module Embed
    # :nodoc:
    MAGIC = "VFSEMBD".to_slice # 7 bytes

    # :nodoc:
    VERSION = 0x01_u8

    # Compression algorithm applied to the embedded ZIP payload.
    enum Compression : UInt8
      None    = 0
      Gzip    = 1
      Zlib    = 2
      Deflate = 3
    end

    # Packages all files under `assets_dir` into a ZIP archive, compresses it
    # with `compression`, and appends the payload + 16-byte trailer to
    # `executable_path` (replacing any previously embedded payload).
    #
    # Returns a `NamedTuple` containing `:file_count`, `:compressed_size`,
    # `:uncompressed_size`, and `:compression`.
    def self.embed(executable_path : String, assets_dir : String, compression : Compression = Compression::Gzip)
      # Create zip of assets
      zip_io = IO::Memory.new
      file_count = 0

      Compress::Zip::Writer.open(zip_io) do |zip|
        Dir.glob(File.join(assets_dir, "**/*")).each do |path|
          next if File.directory?(path)
          relative = Path[path].relative_to(assets_dir).to_s
          File.open(path) do |file|
            zip.add(relative, file)
          end
          file_count += 1
        end
      end
      zip_io.rewind

      # Apply compression
      final_io = compress(zip_io, compression)
      final_io.rewind

      # Check if binary already has embedded data and remove it
      File.open(executable_path, "r+") do |file|
        file_size = file.size

        if file_size >= 16
          # Try to read existing trailer
          file.seek(-16, IO::Seek::End)
          magic = Bytes.new(7)
          file.read_fully(magic)

          if magic == MAGIC
            # Binary already has embedded data - read offset and truncate
            file.read_byte # skip flags byte
            old_offset = file.read_bytes(Int64, IO::ByteFormat::LittleEndian)
            file.truncate(old_offset)
            file.seek(old_offset, IO::Seek::Set)
          else
            # No existing data, append to end
            file.seek(0, IO::Seek::End)
          end
        else
          # File too small to have trailer
          file.seek(0, IO::Seek::End)
        end

        # Write new embedded data and trailer
        offset = file.pos
        IO.copy(final_io, file)

        # Write trailer (16 bytes = 8-byte header + 8-byte offset)
        file.write(MAGIC) # 7 bytes
        flags = (VERSION << 4) | compression.value
        file.write_byte(flags)                                        # 1 byte
        file.write_bytes(offset.to_i64, IO::ByteFormat::LittleEndian) # 8 bytes
      end

      {
        file_count:        file_count,
        compressed_size:   final_io.size,
        uncompressed_size: zip_io.size,
        compression:       compression,
      }
    end

    private def self.compress(io : IO, compression : Compression) : IO::Memory
      case compression
      when .none?
        # Just copy to a new IO::Memory
        result = IO::Memory.new
        IO.copy(io, result)
        result
      when .gzip?
        result = IO::Memory.new
        Compress::Gzip::Writer.open(result) { |gzip_writer| IO.copy(io, gzip_writer) }
        result
      when .zlib?
        result = IO::Memory.new
        Compress::Zlib::Writer.open(result) { |zlib_writer| IO.copy(io, zlib_writer) }
        result
      when .deflate?
        result = IO::Memory.new
        Compress::Deflate::Writer.open(result) { |deflate_writer| IO.copy(io, deflate_writer) }
        result
      else
        raise "Unknown compression: #{compression}"
      end
    end
  end
end
