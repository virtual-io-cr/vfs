# VFS - Virtual File System for Crystal

[![CI](https://github.com/virtual-io-cr/vfs/actions/workflows/ci.yml/badge.svg)](https://github.com/virtual-io-cr/vfs/actions/workflows/ci.yml)

A flexible, pluggable, concurrency-safe virtual file system abstraction for Crystal that provides drop-in replacements for Crystal's core `File` and `Dir` classes. Switch between multiple storage backends (memory, jailed local filesystem, S3, Zip archives, overlay, embedded) without changing your code.

## Features

- **Drop-in Replacement**: `vfs.file` and `vfs.dir` are one-to-one replacements for Crystal's `File` and `Dir` classes
- **Fiber-Local Context Swapping**: Use `VFS::Context.with_vfs(fs) { ... }` to isolate filesystem providers per fiber without global state races
- **Sandbox-Safe**: Optional root-jailing in `VFS.local(root)` (blocks `..` traversal, null bytes, and symlink escapes, also those of links swapped in while a path is resolved), configurable quotas (`max_file_size`, `max_total_bytes`, `max_entries`) in `VFS.memory` & `VFS.zip`, and Zip-Slip / Zip-Bomb protection
- **High-Performance Concurrency**: Built with `Sync::RWLock`, `Atomic` counters, and `Channel`-pooled S3 connections (zero `Mutex`)
- **Multiple Providers**: Memory, Local filesystem (optionally chroot-jailed), S3/RustFS/MinIO, Zip archives (read/write), Overlay (copy-on-write with whiteouts), Embedded
- **Post-Build Embedding**: Embed compressed assets into binaries after compilation with the `vfs-embed` CLI tool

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

# In-memory filesystem (safe default) with optional resource quotas
vfs = VFS.memory(
  max_file_size: 1_048_576_i64,   # 1 MiB per file
  max_total_bytes: 10_485_760_i64, # 10 MiB total
  max_entries: 1000,               # max files + dirs + symlinks
)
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
  endpoint: "https://s3.amazonaws.com", # Optional, for S3-compatible services
)
vfs.file.write("documents/report.pdf", pdf_data)

# Overlay filesystem (union mount with copy-on-write)
# VFS.overlay takes Provider instances (e.g. MemoryProvider, LocalProvider, or fs.provider)
upper = VFS::MemoryProvider.new
lower = VFS::LocalProvider.new("/path/to/base")
vfs = VFS.overlay(upper, lower)
vfs.file.write("/config.txt", "modified") # Goes to upper layer
vfs.file.read("/system.conf")             # Reads from lower if not in upper

# Convenience helper: overlay with an in-memory upper layer
vfs = VFS.overlay_memory(VFS::LocalProvider.new("/path/to/base"))

# Zip filesystem (read/write support for zip archives, with optional quotas)
vfs = VFS.zip(
  "archive.zip",
  max_file_size: 10_485_760_i64,
  max_total_bytes: 52_428_800_i64,
)
vfs.file.write("/new.txt", "data")     # Buffers modification in memory
vfs.provider.as(VFS::ZipProvider).flush # Atomically persists changes to disk

# Zip filesystem with auto-flush (persists automatically after each mutation)
vfs = VFS.zip("archive.zip", auto_flush: true)
vfs.file.write("/new2.txt", "data") # Persisted when handle closes

# Embedded filesystem (post-build asset bundling)
# Files are embedded into the binary using the vfs-embed CLI tool
vfs = VFS.embedded
html = vfs.file.read("/index.html") # Read-only access to embedded files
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

### Using the Context Mixin & Fiber-Local Overrides

The `VFS::Context` mixin replaces `File` and `Dir` in your class scope with VFS-backed versions. Existing code using Crystal's standard `File` and `Dir` classes works unchanged.

```crystal
class MyApp
  include VFS::Context  # Replaces File and Dir in this scope
  with_vfs VFS.local    # Optional: configure class-level default (defaults to VFS.local)

  def save_config(data : String)
    # Uses VFS instead of ::File
    File.write("/config.json", data)
  end

  def load_config : String
    # Uses VFS instead of ::File
    File.read("/config.json")
  end

  def list_files : Array(String)
    # Uses VFS instead of ::Dir
    Dir.children("/")
  end
end

# Uses configured class-level filesystem (VFS.local)
app = MyApp.new
app.save_config("{}")

# Switch class-level default dynamically
MyApp.vfs = VFS.memory
app.save_config("{}")

# Scope an override strictly to the current fiber (safe for concurrent tests/requests)
VFS::Context.with_vfs(VFS.memory) do
  app.save_config(%({"env":"test"}))
  app.load_config # => %({"env":"test"})
end
```

**How it works**: The mixin defines `File` and `Dir` modules in your class scope that shadow Crystal's `::File` and `::Dir`. Calls resolve `VFS::Context.current_vfs?` first (set by `VFS::Context.with_vfs`), falling back to the class-level `vfs` provider.

**Configuration options**:
- Default (no `with_vfs`): Uses `VFS.local` (preserves normal `File`/`Dir` behavior)
- `with_vfs VFS.memory`: Configure class-level default provider
- `MyClass.vfs = ...`: Change class-level default dynamically at runtime
- `VFS::Context.with_vfs(fs) { ... }`: Fiber-local override (restores previous value on block exit)

### File Operations

The `vfs.file` API is a direct one-to-one replacement for Crystal's `File` class:

```crystal
vfs = VFS.memory

# Writing and reading (same as File.write / File.read)
vfs.file.write("/data.txt", "content")
vfs.file.read("/data.txt") # => "content"

# Opening files with blocks
vfs.file.open("/output.txt", "w") do |f|
  f.puts "Line 1"
  f.puts "Line 2"
end

# Reading lines
vfs.file.read_lines("/output.txt") # => ["Line 1", "Line 2"]

# File info
vfs.file.exists?("/data.txt") # => true
vfs.file.size("/data.txt")    # => 7
vfs.file.directory?("/")      # => true

# Creating a file only if there is none yet, in one step (O_CREAT | O_EXCL)
vfs.file.open("/app.lock", "x") { |f| f << "mine" }
vfs.file.open("/app.lock", "x") { } # Raises File::AlreadyExistsError

# Copying, moving, deleting
vfs.file.copy("/data.txt", "/backup.txt")
vfs.file.rename("/backup.txt", "/archive.txt")
vfs.file.delete("/archive.txt")
```

The exclusive modes are `x` and `x+`, each also with a `b`. All providers but S3 (which raises `ArgumentError`) and the read-only ones support them; `Provider#supports_exclusive_create?` tells.

#### Open files

With the memory, local and overlay providers an open file is the file itself, as on any POSIX system, and not a copy of it:

- All handles of a file see each other's writes and truncation at once.
- A handle keeps working after its file is renamed, replaced or deleted. Writing through it never brings a deleted file back.
- Mode `w` creates or empties the file when it is opened, and `a` always writes at the current end.

In an overlay this holds across the copy to the upper layer: handles opened for reading in the lower layer follow the file there.

Zip and S3 handles are buffered instead: a reader sees the file as it was when opened, and a writer stores its content when it is closed.

#### Root jail

`VFS.local(root)` walks every path from the root one directory at a time, by directory handle and without following links in the kernel (`openat` with `O_NOFOLLOW`, and the other `*at` calls). Links are read and followed by the provider itself, never past the root. So another process that swaps directories for symlinks during an operation cannot make it leave the root. Hard links and mounts within the root are not checked, and the root itself is trusted.

### Directory Operations

The `vfs.dir` API is a direct one-to-one replacement for Crystal's `Dir` class:

```crystal
vfs = VFS.memory

# Create directories (same as Dir.mkdir / Dir.mkdir_p)
vfs.dir.mkdir("/app")
vfs.dir.mkdir_p("/app/logs/2024") # Creates parent directories

# List contents
vfs.file.write("/app/config.json", "{}")
vfs.file.write("/app/data.db", "")
vfs.dir.children("/app") # => ["logs", "config.json", "data.db"]

# Change directory with block (fiber-local virtual CWD)
vfs.dir.cd("/app") do
  vfs.file.write("local.txt", "data") # Creates /app/local.txt
end

# Glob patterns (absolute or relative to current virtual CWD)
vfs.file.write("/app/test1.txt", "")
vfs.file.write("/app/test2.txt", "")
vfs.file.write("/app/data.json", "")

vfs.dir.glob("/app/*.txt") # => ["/app/local.txt", "/app/test1.txt", "/app/test2.txt"]
vfs.dir.glob("**/*.json")  # => ["/app/config.json", "/app/data.json"]
```

### S3 Provider Features

```crystal
# Basic S3 filesystem
vfs = VFS.s3(bucket: "my-bucket", region: "us-east-1")

# Custom timeouts via VFS::S3Provider directly
s3_provider = VFS::S3Provider.new(
  bucket: "my-bucket",
  region: "us-east-1",
  endpoint: "http://localhost:9000",
  connect_timeout: 5.seconds,
  read_timeout: 30.seconds,
  write_timeout: 30.seconds,
)
vfs = VFS::FileSystem.new(s3_provider)

# Read mode - uses Range GET for efficient seeking
vfs.file.open("large-file.bin", "r") do |f|
  f.seek(1000) # Only fetches data from position 1000
  buf = Bytes.new(100)
  n = f.read(buf)
  chunk = buf[0, n]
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

# Release pooled keep-alive HTTP connections when done
provider.close
```

### Zip Provider Features

```crystal
# Create or open existing zip archive (read/write) with optional decompression quotas
vfs = VFS.zip(
  "myarchive.zip",
  max_file_size: 10_485_760_i64,
  max_total_bytes: 52_428_800_i64,
)

# Write files to zip
vfs.file.write("/data.txt", "content")
vfs.file.write("/config.json", "{}")

# Read files from zip
content = vfs.file.read("/data.txt")

# Create directories
vfs.dir.mkdir("/documents")

# List contents
vfs.dir.children("/") # => ["data.txt", "config.json", "documents"]

# Modifications are buffered - flush to atomically write to disk
provider = vfs.provider.as(VFS::ZipProvider)
provider.flush

# Read-only mode (prevents accidental modifications)
vfs = VFS.zip("archive.zip", readonly: true)
vfs.file.write("/new.txt", "data") # Raises VFS::ReadOnlyError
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
# ✓ Successfully embedded 45000 bytes (Gzip)
#
# Done! Run 'myapp' to use the embedded assets.
```

**Step 3: Ship and run**
```bash
./myapp # Assets are embedded - works anywhere!
```

**Compression options:**
- `--compression=none` - No compression (fastest embedding)
- `--compression=gzip` - Gzip compression (default, good balance)
- `--compression=zlib` - Zlib compression
- `--compression=deflate` - Deflate compression

**Re-embedding:**
The `vfs-embed` tool detects existing embedded data and replaces it, making it safe to run multiple times during development.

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

1. Fork it (<https://github.com/virtual-io-cr/vfs/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Stephen Belanger](https://github.com/qard) - creator and maintainer
