# VFS - Virtual File System for Crystal

[![CI](https://github.com/virtual-io-cr/vfs/actions/workflows/ci.yml/badge.svg)](https://github.com/virtual-io-cr/vfs/actions/workflows/ci.yml)

A flexible, pluggable, concurrency-safe virtual file system abstraction for Crystal that provides drop-in replacements for Crystal's core `File` and `Dir` classes. Switch between multiple storage backends (memory, jailed local filesystem, S3, Zip archives, overlay, embedded) without changing your code.

## Features

- **Drop-in Replacement**: `vfs.file` and `vfs.dir` are one-to-one replacements for Crystal's `File` and `Dir` classes
- **Fiber-Local Context Swapping**: Use `VFS::Context` (`with_vfs`) to isolate filesystem providers per fiber without global state races
- **Sandbox-Safe**: Optional root-jailing in `VFS.local(root)` (blocks `..` traversal, null bytes, and symlink escapes), configurable quotas (`max_file_size`, `max_total_bytes`, `max_entries`) in `MemoryProvider` & `ZipProvider`, and Zip-Slip / Zip-Bomb protection
- **High-Performance Concurrency**: Built with `Sync::RWLock`, `Atomic` counters, and `Channel`-pooled S3 connections (zero `Mutex`)
- **Multiple Providers**: Memory, Local filesystem (optionally chroot-jailed), S3/RustFS/MinIO, Zip archives (read/write), Overlay (copy-on-write with whiteouts), Embedded
- **Post-Build Embedding**: Embed compressed assets into binaries after compilation with `vfs-embed` CLI tool

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     vfs:
       github: virtual-io-cr/vfs
   ```

2. Run `shards install`

## Usage

### Basic Usage

```crystal
require "vfs"

# In-memory filesystem (safe default)
vfs = VFS.memory
vfs.file.write("/hello.txt", "Hello, World!")
vfs.file.read("/hello.txt") # => "Hello, World!"

# Local filesystem (unrestricted or root-jailed for sandboxing)
vfs = VFS.local("/path/to/sandbox") # blocks '..' and symlink escapes outside root
vfs.file.write("/test.txt", "data")

# S3 or S3-compatible storage (MinIO, DigitalOcean Spaces, etc.)
vfs = VFS.s3(
  bucket: "my-bucket",
  region: "us-east-1",
  access_key: ENV["AWS_ACCESS_KEY_ID"],
  secret_key: ENV["AWS_SECRET_ACCESS_KEY"],
  endpoint: "https://s3.amazonaws.com"  # Optional, for S3-compatible services
)
vfs.file.write("documents/report.pdf", pdf_data)

# Overlay filesystem (union mount with copy-on-write)
# Writes go to upper layer, reads check upper then lower
upper = VFS.memory
lower = VFS.local
vfs = VFS.overlay(upper, lower)
vfs.file.write("config.txt", "modified")  # Goes to upper layer
vfs.file.read("system.conf")              # Reads from lower if not in upper

# Zip filesystem (read/write support for zip archives)
vfs = VFS.zip("archive.zip")
vfs.file.write("/new.txt", "data")  # Modifies zip!
vfs.provider.as(VFS::ZipProvider).flush  # Write changes to disk

# Zip filesystem with auto-flush (slower, but no manual flush)
vfs = VFS.zip("archive.zip", auto_flush: true)
vfs.file.write("/new2.txt", "data")  # Persisted when handle closes

# Embedded filesystem (post-build asset bundling)
# Files are embedded into the binary using the vfs-embed CLI tool
vfs = VFS.embedded
html = vfs.file.read("/index.html")  # Read-only access to embedded files
```

**Building with embedded assets:**
```bash
# 1. Build your app normally
crystal build --release src/myapp.cr -o myapp

# 2. Embed assets using vfs-embed CLI tool
vfs-embed myapp ./assets --compression=gzip

# 3. Ship single binary with embedded assets
./myapp
```

### Using the Context Mixin

The `VFS::Context` mixin replaces `File` and `Dir` in your class scope with VFS-backed versions. This allows existing code using Crystal's standard `File` and `Dir` classes to work unchanged - simply include the mixin and your file operations automatically use the VFS provider.

```crystal
class MyApp
  include VFS::Context  # Replaces File and Dir in this scope
  with_vfs VFS.local    # Optional: configure provider at class level

  def save_config(data : String)
    # This File.write now uses VFS instead of Crystal's File class
    File.write("config.json", data)
  end

  def load_config : String
    # This File.read now uses VFS instead of Crystal's File class
    File.read("config.json")
  end

  def list_files : Array(String)
    # This Dir.children now uses VFS instead of Crystal's Dir class
    Dir.children(".")
  end
end

# Uses configured filesystem (VFS.local in this case)
app = MyApp.new
app.save_config("{}")  # Writes to actual disk

# Can also switch providers dynamically
MyApp.vfs = VFS.memory
app.save_config("{}")  # Now writes to memory

# Or use S3
MyApp.vfs = VFS.s3(bucket: "my-bucket", region: "us-east-1")
app.save_config("{}")  # Now writes to S3
```

**How it works**: The mixin defines `File` and `Dir` modules in your class scope that shadow Crystal's `::File` and `::Dir`. All method calls are automatically forwarded to the VFS provider. Your code remains unchanged - it's a true drop-in replacement.

**Configuration options**:
- Default (no `with_vfs`): Uses local filesystem (preserves normal File/Dir behavior)
- `with_vfs VFS.local`: Explicitly use local filesystem
- `with_vfs VFS.s3(...)`: Use S3 or S3-compatible storage
- `with_vfs VFS.memory`: Use in-memory filesystem for testing/safety
- `MyClass.vfs = ...`: Change provider dynamically at runtime

### File Operations

The `vfs.file` API is a direct one-to-one replacement for Crystal's `File` class - all methods work identically:

```crystal
vfs = VFS.memory

# Writing and reading (same as File.write / File.read)
vfs.file.write("/data.txt", "content")
vfs.file.read("/data.txt")

# Opening files with blocks
vfs.file.open("/output.txt", "w") do |f|
  f.puts "Line 1"
  f.puts "Line 2"
end

# Reading lines
vfs.file.read_lines("/output.txt") # => ["Line 1", "Line 2"]

# File info
vfs.file.exists?("/data.txt")  # => true
vfs.file.size("/data.txt")     # => 7
vfs.file.directory?("/")       # => false

# Copying, moving, deleting
vfs.file.copy("/data.txt", "/backup.txt")
vfs.file.rename("/backup.txt", "/archive.txt")
vfs.file.delete("/archive.txt")
```

### Directory Operations

The `vfs.dir` API is a direct one-to-one replacement for Crystal's `Dir` class - all methods work identically:

```crystal
vfs = VFS.memory

# Create directories (same as Dir.mkdir / Dir.mkdir_p)
vfs.dir.mkdir("/app")
vfs.dir.mkdir_p("/app/logs/2024")  # Creates parent directories

# List contents
vfs.file.write("/app/config.json", "{}")
vfs.file.write("/app/data.db", "")
vfs.dir.children("/app")  # => ["config.json", "data.db"]

# Change directory with block
vfs.dir.cd("/app") do
  file.write("local.txt", "data")  # Creates /app/local.txt
end

# Glob patterns
vfs.file.write("/app/test1.txt", "")
vfs.file.write("/app/test2.txt", "")
vfs.file.write("/app/data.json", "")
vfs.dir.glob("*.txt")      # => ["/app/test1.txt", "/app/test2.txt"]
vfs.dir.glob("**/*.json")  # => ["/app/data.json"]
```

### S3 Provider Features

```crystal
# S3 provider supports all file modes with streaming I/O
vfs = VFS.s3(bucket: "my-bucket", region: "us-east-1")

# Read mode - uses Range GET for efficient seeking
vfs.file.open("large-file.bin", "r") do |f|
  f.seek(1000)  # Only fetches data from position 1000
  f.read(100)
end

# Write mode - uses multipart upload for large files
vfs.file.open("output.bin", "w") do |f|
  # Streams data in 5MB chunks, no full buffering
  1000.times { f.write(random_data) }
end

# Append mode - server-side copy + new data
vfs.file.open("log.txt", "a") do |f|
  f.puts "New log entry"
end

# Optional: Enable metadata storage in S3
provider = vfs.provider.as(VFS::S3Provider)
provider.store_metadata = true

# Now chmod/utime work (stored in x-amz-meta-* headers)
vfs.file.chmod("file.txt", 0o755)
```

### Zip Provider Features

```crystal
# Create or open existing zip archive (read/write)
vfs = VFS.zip("myarchive.zip")

# Write files to zip
vfs.file.write("/data.txt", "content")
vfs.file.write("/config.json", "{}")

# Read files from zip
content = vfs.file.read("/data.txt")

# Create directories
vfs.dir.mkdir("/documents")

# List contents
vfs.dir.children("/")  # => ["data.txt", "config.json", "documents"]

# Modifications are buffered - flush to write to disk
provider = vfs.provider.as(VFS::ZipProvider)
provider.flush

# Read-only mode (prevents accidental modifications)
vfs = VFS.zip("archive.zip", readonly: true)
vfs.file.write("/new.txt", "data")  # Raises VFS::ReadOnlyError
```

### Embedded Provider with vfs-embed

The embedded provider uses a post-build binary embedding technique - no code generation required!

**Step 1: Build your app normally**
```crystal
# src/myapp.cr
require "vfs"

vfs = VFS.embedded
puts vfs.file.read("/index.html")
puts vfs.dir.children("/")
```

```bash
crystal build --release src/myapp.cr -o myapp
```

**Step 2: Embed assets using vfs-embed CLI**
```bash
# Build the vfs-embed tool
crystal build src/cli/vfs_embed.cr -o vfs-embed

# Embed assets into your compiled binary
./vfs-embed myapp ./assets --compression=gzip

# Output:
# Creating zip archive of ./assets...
# Added 42 files to archive
# Applying gzip compression...
# Compressed 125000 bytes to 45000 bytes (64.0% reduction)
# Writing 45000 bytes of embedded data at offset 2450000...
# ✓ Successfully embedded 45000 bytes (v1, Gzip)
#   Executable size: 2450000 -> 2495016 bytes (+45016 bytes)
```

**Step 3: Ship and run**
```bash
./myapp  # Assets are embedded - works anywhere!
```

**Compression options:**
- `--compression=none` - No compression (fastest embedding)
- `--compression=gzip` - Gzip compression (default, good balance)
- `--compression=zlib` - Zlib compression
- `--compression=deflate` - Deflate compression

**Re-embedding:**
The vfs-embed tool detects existing embedded data and replaces it, making it safe to run multiple times during development.

## Development

### Running Tests

```bash
# Install dependencies
shards install

# Run all tests (without S3)
crystal spec

# Format code
crystal tool format
```

### Testing with S3 (using MinIO)

Start MinIO using docker-compose:

```bash
# Start MinIO in the background
docker-compose up -d

# Wait a few seconds for MinIO to initialize
sleep 5

# Run tests with S3 support
VFS_S3_TEST_BUCKET=vfs-test \
VFS_S3_ENDPOINT=http://localhost:9000 \
AWS_ACCESS_KEY_ID=minioadmin \
AWS_SECRET_ACCESS_KEY=minioadmin \
AWS_REGION=us-east-1 \
crystal spec

# Stop MinIO when done
docker-compose down
```

MinIO Console is available at http://localhost:9001 (login: minioadmin / minioadmin)

## Contributing

1. Fork it (<https://github.com/Sequins-dev/crystal-vfs/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Stephen Belanger](https://github.com/qard) - creator and maintainer
