require "../src/vfs"
require "benchmark"
require "file_utils"

# Benchmark data loaded from files
TEST_DATA_DIR = "#{__DIR__}/test_data"

# Check if test data exists, provide helpful error if not
unless Dir.exists?(TEST_DATA_DIR)
  STDERR.puts "Error: Test data not found!"
  STDERR.puts "Please run: crystal run benchmark/generate_test_data.cr"
  STDERR.puts "Or use: make benchmark"
  exit 1
end

SMALL_DATA  = File.read("#{TEST_DATA_DIR}/bench-small.txt")  # 1 KB
MEDIUM_DATA = File.read("#{TEST_DATA_DIR}/bench-medium.txt") # 100 KB
LARGE_DATA  = File.read("#{TEST_DATA_DIR}/bench-large.txt")  # 1 MB

# Provider setup
record ProviderConfig,
  name : String,
  vfs : VFS::FileSystem,
  base_path : String,
  read_only : Bool = false

# Setup test files (for writable providers)
def setup_test_files(vfs : VFS::FileSystem, base_path : String, provider_name : String)
  print "  Setting up #{provider_name}..."
  STDOUT.flush

  vfs.file.write("#{base_path}bench-small.txt", SMALL_DATA)
  print " small"
  STDOUT.flush

  vfs.file.write("#{base_path}bench-medium.txt", MEDIUM_DATA)
  print " medium"
  STDOUT.flush

  vfs.file.write("#{base_path}bench-large.txt", LARGE_DATA)
  print " large"
  STDOUT.flush

  begin
    vfs.dir.mkdir_p("#{base_path}bench-dir")
    print " dir"
    STDOUT.flush
  rescue
    # Some providers may not need explicit directory creation
  end

  100.times do |i|
    vfs.file.write("#{base_path}bench-dir/file#{i}.txt", "content#{i}")
    if (i + 1) % 25 == 0
      print " #{i + 1}"
      STDOUT.flush
    end
  end

  puts " ✓"
end

# Cleanup test files
def cleanup(vfs : VFS::FileSystem, base_path : String)
  vfs.file.delete?("#{base_path}bench-small.txt")
  vfs.file.delete?("#{base_path}bench-medium.txt")
  vfs.file.delete?("#{base_path}bench-large.txt")
  if vfs.dir.exists?("#{base_path}bench-dir")
    vfs.dir.children("#{base_path}bench-dir").each do |child|
      vfs.file.delete?("#{base_path}bench-dir/#{child}")
    end
    vfs.dir.rmdir("#{base_path}bench-dir")
  end
rescue
  # Ignore cleanup errors
end

# Benchmark a specific operation across all providers
def benchmark_operation(name : String, providers : Array(ProviderConfig), read_only : Bool = false, &block : VFS::FileSystem, String -> Nil)
  puts "\n#{"=" * 80}"
  puts "#{name}"
  puts "=" * 80

  Benchmark.ips(warmup: 1.seconds, calculation: 2.seconds) do |x|
    providers.each do |provider|
      # Skip read-only providers for write operations
      if read_only && provider.read_only
        next
      end

      x.report(provider.name) do
        block.call(provider.vfs, provider.base_path)
      end
    end
  end
end

# Main
puts "VFS Provider Benchmarks"
puts "=" * 80
puts "\nComparing operations across providers"
puts "Local provider is the baseline (uses Crystal's File/Dir directly)\n"

# Setup providers
local_vfs = VFS.local
temp_dir = File.tempname("vfs_benchmark_")
Dir.mkdir_p(temp_dir)
at_exit { FileUtils.rm_rf(temp_dir) }

providers = [
  ProviderConfig.new("Local", local_vfs, "#{temp_dir}/"),
  ProviderConfig.new("Memory", VFS.memory, "/"),
  ProviderConfig.new("Overlay", VFS.overlay(VFS::MemoryProvider.new, VFS::MemoryProvider.new), "/"),
]

# Add Embedded if benchmark binary has embedded test_data (via vfs-embed)
begin
  providers << ProviderConfig.new("Embedded", VFS.embedded, "/", read_only: true)
  puts "✓ Embedded provider enabled"
rescue
  puts "ℹ Embedded provider skipped (run vfs-embed on benchmark binary to include)"
end

# Add S3 if configured
if ENV["VFS_S3_TEST_BUCKET"]?
  begin
    vfs_s3 = VFS.s3(
      bucket: ENV["VFS_S3_TEST_BUCKET"],
      region: ENV["AWS_REGION"]? || "us-east-1",
      access_key: ENV["AWS_ACCESS_KEY_ID"]?,
      secret_key: ENV["AWS_SECRET_ACCESS_KEY"]?,
      endpoint: ENV["VFS_S3_ENDPOINT"]?
    )
    providers << ProviderConfig.new("S3", vfs_s3, "")
    puts "✓ S3 provider enabled"
  rescue ex
    puts "⚠ S3 provider failed to initialize: #{ex.message}"
  end
else
  puts "ℹ S3 provider skipped (env vars not set)"
  puts "  Run 'make benchmark' to include S3 benchmarks"
end

# Setup test files for writable providers
puts "\nSetting up test files for each provider:"
providers.each do |provider|
  next if provider.read_only
  setup_test_files(provider.vfs, provider.base_path, provider.name)
end

# Note about read-only providers
if providers.any?(&.read_only)
  puts "\nNote: Read-only providers (Embedded) are excluded from write benchmarks\n"
end

# File I/O Operations - Write (writable providers only)
benchmark_operation("write large (1 MB)", providers, read_only: true) do |vfs, path|
  vfs.file.write("#{path}temp.bin", LARGE_DATA)
  vfs.file.delete("#{path}temp.bin")
end

# File I/O Operations - Read (all providers)
benchmark_operation("read large (1 MB)", providers) do |vfs, path|
  vfs.file.read("#{path}bench-large.txt")
end

benchmark_operation("write medium (100 KB)", providers, read_only: true) do |vfs, path|
  vfs.file.write("#{path}temp.bin", MEDIUM_DATA)
  vfs.file.delete("#{path}temp.bin")
end

benchmark_operation("read medium (100 KB)", providers) do |vfs, path|
  vfs.file.read("#{path}bench-medium.txt")
end

benchmark_operation("write small (1 KB)", providers, read_only: true) do |vfs, path|
  vfs.file.write("#{path}temp.bin", SMALL_DATA)
  vfs.file.delete("#{path}temp.bin")
end

benchmark_operation("read small (1 KB)", providers) do |vfs, path|
  vfs.file.read("#{path}bench-small.txt")
end

# Metadata Operations (all providers)
benchmark_operation("exists?", providers) do |vfs, path|
  vfs.file.exists?("#{path}bench-small.txt")
end

benchmark_operation("info", providers) do |vfs, path|
  vfs.file.info("#{path}bench-small.txt")
end

benchmark_operation("size", providers) do |vfs, path|
  vfs.file.size("#{path}bench-small.txt")
end

# File Operations (writable providers only)
benchmark_operation("copy", providers, read_only: true) do |vfs, path|
  vfs.file.copy("#{path}bench-small.txt", "#{path}temp-copy.txt")
  vfs.file.delete("#{path}temp-copy.txt")
end

benchmark_operation("rename", providers, read_only: true) do |vfs, path|
  vfs.file.write("#{path}temp-src.txt", "data")
  vfs.file.rename("#{path}temp-src.txt", "#{path}temp-dst.txt")
  vfs.file.delete("#{path}temp-dst.txt")
end

# Directory Operations
benchmark_operation("mkdir", providers, read_only: true) do |vfs, path|
  vfs.dir.mkdir("#{path}temp-dir")
  vfs.dir.rmdir("#{path}temp-dir")
end

benchmark_operation("mkdir_p", providers, read_only: true) do |vfs, path|
  vfs.dir.mkdir_p("#{path}temp/a/b/c")
  vfs.dir.rmdir("#{path}temp/a/b/c")
  vfs.dir.rmdir("#{path}temp/a/b")
  vfs.dir.rmdir("#{path}temp/a")
  vfs.dir.rmdir("#{path}temp")
end

benchmark_operation("children (100 files)", providers) do |vfs, path|
  vfs.dir.children("#{path}bench-dir")
end

benchmark_operation("entries (100 files)", providers) do |vfs, path|
  vfs.dir.entries("#{path}bench-dir")
end

# Cleanup
providers.each do |provider|
  next if provider.read_only
  cleanup(provider.vfs, provider.base_path)
end

puts "\n#{"=" * 80}"
puts "Benchmark Complete!"
puts "=" * 80
