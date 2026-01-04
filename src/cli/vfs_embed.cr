#!/usr/bin/env crystal

# Usage: vfs-embed <executable> <assets_dir> [--compression=none|gzip|zlib|deflate]
require "../vfs"
require "option_parser"

exe_path = ""
assets_dir = ""
compression = VFS::Embed::Compression::Gzip # Default to gzip

OptionParser.parse do |parser|
  parser.banner = "Usage: vfs-embed <executable> <assets_dir> [options]"
  parser.on("-c TYPE", "--compression=TYPE", "Compression: none, gzip, zlib, deflate (default: gzip)") do |type|
    compression = case type.downcase
                  when "none"    then VFS::Embed::Compression::None
                  when "gzip"    then VFS::Embed::Compression::Gzip
                  when "zlib"    then VFS::Embed::Compression::Zlib
                  when "deflate" then VFS::Embed::Compression::Deflate
                  else                raise "Unknown compression: #{type}"
                  end
  end
  parser.on("-h", "--help", "Show help") { puts parser; exit }
  parser.unknown_args do |args|
    if args.size < 2
      puts parser
      puts "\nError: Missing required arguments"
      exit 1
    end
    exe_path = args[0]
    assets_dir = args[1]
  end
end

if exe_path.empty? || assets_dir.empty?
  puts "Error: Missing executable path or assets directory"
  exit 1
end

unless File.exists?(exe_path)
  puts "Error: Executable not found: #{exe_path}"
  exit 1
end

unless Dir.exists?(assets_dir)
  puts "Error: Assets directory not found: #{assets_dir}"
  exit 1
end

# Embed assets using the API
puts "Creating zip archive of #{assets_dir}..."
result = VFS::Embed.embed(exe_path, assets_dir, compression)

puts "Added #{result[:file_count]} files to archive"
puts "Applying #{compression.to_s.downcase} compression..."

ratio = ((1.0 - result[:compressed_size].to_f / result[:uncompressed_size].to_f) * 100).round(1)
puts "Compressed #{result[:uncompressed_size]} bytes to #{result[:compressed_size]} bytes (#{ratio}% reduction)"

puts "✓ Successfully embedded #{result[:compressed_size]} bytes (#{compression})"
puts "\nDone! Run '#{exe_path}' to use the embedded assets."
