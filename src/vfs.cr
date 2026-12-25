require "logit"

require "./vfs/version"
require "./vfs/file_info"
require "./vfs/open_mode"
require "./vfs/provider"
require "./vfs/virtual_file"
require "./vfs/virtual_dir"
require "./vfs/file_proxy"
require "./vfs/dir_proxy"
require "./vfs/glob"
require "./vfs/file_system"
require "./vfs/context"
require "./vfs/embed"
require "./vfs/providers/local"
require "./vfs/providers/memory"
require "./vfs/providers/s3"
require "./vfs/providers/overlay"
require "./vfs/providers/zip"
require "./vfs/providers/embedded"

# Virtual File System (VFS) abstraction for Crystal.
#
# Provides concurrency-safe, pluggable filesystem backends (`MemoryProvider`,
# `LocalProvider`, `OverlayProvider`, `ZipProvider`, `S3Provider`,
# `EmbeddedProvider`) behind drop-in `File` and `Dir` proxies (`vfs.file` and
# `vfs.dir`) as well as the `VFS::Context` scoping mixin.
#
# ```
# require "vfs"
#
# vfs = VFS.memory
# vfs.file.write("/hello.txt", "Hello, VFS!")
# vfs.file.read("/hello.txt") # => "Hello, VFS!"
# ```
module VFS
  # Creates an in-memory `FileSystem` backed by `MemoryProvider`.
  #
  # Optional quotas bound memory usage for untrusted workloads:
  # - `max_file_size`: maximum byte size of any single file
  # - `max_total_bytes`: maximum total byte size across all files
  # - `max_entries`: maximum combined count of files, directories, and symlinks
  #
  # ```
  # vfs = VFS.memory(max_file_size: 1_048_576_i64, max_entries: 100)
  # vfs.file.write("/note.txt", "hello")
  # ```
  def self.memory(
    max_file_size : Int64? = nil,
    max_total_bytes : Int64? = nil,
    max_entries : Int32? = nil,
  ) : FileSystem
    FileSystem.new(MemoryProvider.new(
      max_file_size: max_file_size,
      max_total_bytes: max_total_bytes,
      max_entries: max_entries,
    ))
  end

  # Creates a local `FileSystem` backed by `LocalProvider`.
  #
  # Pass `root` to jail all operations inside a canonical host directory,
  # blocking `..` traversal, null bytes, and symlink escapes outside `root`.
  #
  # ```
  # vfs = VFS.local("/tmp/sandbox")
  # vfs.file.write("/data.txt", "sandboxed")
  # ```
  def self.local(root : String? = nil) : FileSystem
    FileSystem.new(LocalProvider.new(root))
  end

  # Creates an S3 or S3-compatible `FileSystem` backed by `S3Provider`.
  #
  # Credentials default to `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`
  # environment variables when omitted. For custom HTTP timeouts, instantiate
  # `VFS::S3Provider.new(...)` directly and wrap it in `VFS::FileSystem.new`.
  #
  # ```
  # vfs = VFS.s3(
  #   bucket: "my-bucket",
  #   region: "us-east-1",
  #   endpoint: "http://localhost:9000",
  # )
  # ```
  def self.s3(
    bucket : String,
    region : String = "us-east-1",
    access_key : String? = nil,
    secret_key : String? = nil,
    endpoint : String? = nil,
  ) : FileSystem
    FileSystem.new(S3Provider.new(bucket, region, access_key, secret_key, endpoint))
  end

  # Creates a copy-on-write overlay `FileSystem` with a writable `upper`
  # provider layered over a read-only `lower` provider.
  #
  # Pass `metadata_path` to persist whiteout and opaque-directory metadata
  # inside `upper`.
  #
  # ```
  # vfs = VFS.overlay(
  #   VFS::MemoryProvider.new,
  #   VFS::LocalProvider.new("/etc/defaults"),
  # )
  # ```
  def self.overlay(upper : Provider, lower : Provider, metadata_path : String? = nil) : FileSystem
    FileSystem.new(OverlayProvider.new(upper, lower, metadata_path))
  end

  # Convenience helper that layers a fresh `MemoryProvider` over `lower`.
  #
  # ```
  # vfs = VFS.overlay_memory(VFS::LocalProvider.new("/etc/defaults"))
  # ```
  def self.overlay_memory(lower : Provider, metadata_path : String? = nil) : FileSystem
    overlay(MemoryProvider.new, lower, metadata_path)
  end

  # Opens a ZIP archive at `path` as a `FileSystem` backed by `ZipProvider`.
  #
  # Set `readonly: true` to reject mutations, `auto_flush: true` to persist
  # after every write, and `max_file_size` / `max_total_bytes` to guard against
  # zip bombs.
  #
  # ```
  # vfs = VFS.zip("archive.zip", readonly: true, max_total_bytes: 50_000_000_i64)
  # vfs.file.read("/README.md")
  # ```
  def self.zip(
    path : String,
    readonly : Bool = false,
    auto_flush : Bool = false,
    max_file_size : Int64? = nil,
    max_total_bytes : Int64? = nil,
  ) : FileSystem
    io = ::File.open(path, readonly ? "r" : "r+")
    FileSystem.new(ZipProvider.new(
      io,
      readonly,
      auto_flush: auto_flush,
      max_file_size: max_file_size,
      max_total_bytes: max_total_bytes,
    ))
  end

  # Opens a ZIP archive from an in-memory or seekable `IO` as a `FileSystem`.
  #
  # ```
  # vfs = VFS.zip(io, readonly: true)
  # ```
  def self.zip(
    io : IO,
    readonly : Bool = false,
    auto_flush : Bool = false,
    max_file_size : Int64? = nil,
    max_total_bytes : Int64? = nil,
  ) : FileSystem
    FileSystem.new(ZipProvider.new(
      io,
      readonly,
      auto_flush: auto_flush,
      max_file_size: max_file_size,
      max_total_bytes: max_total_bytes,
    ))
  end

  # Creates a read-only `FileSystem` reading assets embedded into the running
  # executable by the `vfs-embed` CLI tool or `VFS::Embed.embed`.
  #
  # ```
  # vfs = VFS.embedded
  # html = vfs.file.read("/index.html")
  # ```
  def self.embedded : FileSystem
    FileSystem.new(EmbeddedProvider.new)
  end

  # Returns a safe default `FileSystem` (a fresh `VFS.memory` instance).
  def self.default : FileSystem
    memory
  end
end
