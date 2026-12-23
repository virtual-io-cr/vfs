require "logit"

require "./vfs/version"
require "./vfs/file_info"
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

module VFS
  # In-memory filesystem (safe default - won't touch real disk)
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

  # Local filesystem (wraps real File/Dir)
  # Pass `root` to jail all operations inside a canonical directory.
  def self.local(root : String? = nil) : FileSystem
    FileSystem.new(LocalProvider.new(root))
  end

  # S3 and S3-compatible storage
  def self.s3(
    bucket : String,
    region : String = "us-east-1",
    access_key : String? = nil,
    secret_key : String? = nil,
    endpoint : String? = nil,
  ) : FileSystem
    FileSystem.new(S3Provider.new(bucket, region, access_key, secret_key, endpoint))
  end

  # Overlay filesystem with upper (read-write) and lower (read-only) layers
  def self.overlay(upper : Provider, lower : Provider, metadata_path : String? = nil) : FileSystem
    FileSystem.new(OverlayProvider.new(upper, lower, metadata_path))
  end

  # Convenience method: overlay with in-memory upper layer
  def self.overlay_memory(lower : Provider, metadata_path : String? = nil) : FileSystem
    overlay(MemoryProvider.new, lower, metadata_path)
  end

  # Zip file filesystem (read/write)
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

  # Zip filesystem from IO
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

  # Embedded filesystem (runtime - reads from executable binary)
  # Requires assets to be embedded using vfs-embed CLI tool
  def self.embedded : FileSystem
    FileSystem.new(EmbeddedProvider.new)
  end

  # Default is memory for safety
  def self.default : FileSystem
    memory
  end
end
