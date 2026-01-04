require "./s3/*"

module VFS
  # S3Provider implements the Provider interface for Amazon S3 and S3-compatible storage.
  #
  # ## Features
  # - Streaming reads and writes (no full file buffering)
  # - Range GET for efficient seeking
  # - Multipart upload for large files
  # - Server-side copy for efficient operations
  #
  # ## Limitations
  # - Read-write modes (r+, w+, a+) use incremental commits - higher API cost
  # - Rename is not atomic (copy + delete)
  # - Symlinks and hard links not supported
  # - Permissions/ownership only work with `store_metadata = true`
  #
  # ## Configuration
  # ```
  # provider = VFS::S3Provider.new(
  #   bucket: "my-bucket",
  #   region: "us-west-2",
  #   access_key: ENV["AWS_ACCESS_KEY_ID"],     # or auto-detected
  #   secret_key: ENV["AWS_SECRET_ACCESS_KEY"], # or auto-detected
  #   endpoint: "https://..."                   # For MinIO, DigitalOcean Spaces, etc.
  # )
  #
  # provider.store_metadata = true         # Enable permissions/time metadata
  # provider.read_buffer_size = 512 * 1024 # Larger buffer for faster sequential reads
  # ```
  #
  # ## Performance Tuning
  # - `read_buffer_size` (default: 256KB) controls read buffering
  # - Larger buffers reduce HTTP requests but use more memory
  # - Recommended: 128KB-512KB for most workloads, 1MB+ for high-latency connections
  # ```
  class S3Provider < Provider
    # Configuration for metadata storage
    property? store_metadata : Bool = false

    # Read buffer size for streaming reads (default 1MB)
    # Larger buffers reduce HTTP requests but use more memory
    property read_buffer_size : Int32 = 1024 * 1024

    @client : S3::Client

    def initialize(
      bucket : String,
      region : String = "us-east-1",
      access_key : String? = nil,
      secret_key : String? = nil,
      endpoint : String? = nil,
    )
      @client = S3::Client.new(bucket, region, access_key, secret_key, endpoint)
    end

    # Override to indicate permissions support depends on metadata storage
    def supports_permissions? : Bool
      store_metadata?
    end

    # S3 doesn't support arbitrary modification times without metadata storage
    def supports_utime? : Bool
      store_metadata?
    end

    # S3 delete is idempotent - doesn't raise error for non-existent files
    def delete_raises_on_missing? : Bool
      false
    end

    # S3 mkdir is idempotent - PUT is idempotent
    def mkdir_raises_on_exists? : Bool
      false
    end

    # === PRIMITIVES ===

    def open(path : Path | String, mode : String) : IO
      key = normalize_key(path)

      case mode
      when "r", "rb"
        S3::ReadOnlyIO.new(@client, key, @read_buffer_size)
      when "w", "wb"
        S3::WriteOnlyIO.new(@client, key)
      when "a", "ab"
        S3::AppendOnlyIO.new(@client, key)
      when "r+", "r+b", "rb+"
        S3::ReadWriteIO.new(@client, key, mode)
      when "w+", "w+b", "wb+"
        S3::ReadWriteIO.new(@client, key, mode)
      when "a+", "a+b", "ab+"
        S3::ReadWriteIO.new(@client, key, mode)
      else
        raise ArgumentError.new("Unsupported mode: #{mode}")
      end
    end

    def info(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo
      info?(path, follow_symlinks) || raise File::NotFoundError.new("Not found", file: path.to_s)
    end

    def info?(path : Path | String, follow_symlinks : Bool = true) : VFS::FileInfo?
      key = normalize_key(path)

      # Check if it's a "directory" (ends with / or has objects under it)
      if key.ends_with?("/") || directory?(key)
        return VFS::FileInfo.new(
          type: File::Type::Directory,
          permissions: File::Permissions.new(0o755),
          size: 0_i64,
          modification_time: Time.utc,
          flags: File::Flags::None,
          owner_id: "0",
          group_id: "0",
          path: key
        )
      end

      response = @client.head_object(key)
      return nil if response.status_code == 404

      size = response.headers["Content-Length"]?.try(&.to_i64) || 0_i64

      # Check for custom mtime metadata first, fallback to Last-Modified
      mtime = if custom_mtime = response.headers["x-amz-meta-vfs-mtime"]?
                Time.unix(custom_mtime.to_i64)
              else
                parse_time(response.headers["Last-Modified"]?)
              end

      permissions = parse_permissions(response.headers["x-amz-meta-vfs-permissions"]?)

      VFS::FileInfo.new(
        type: File::Type::File,
        permissions: permissions,
        size: size,
        modification_time: mtime,
        flags: File::Flags::None,
        owner_id: "0",
        group_id: "0",
        path: key
      )
    end

    def delete_file(path : Path | String) : Nil
      key = normalize_key(path)
      response = @client.delete_object(key)
      raise File::Error.new("Failed to delete file", file: path.to_s) unless response.status_code == 204
    end

    # Optimized read - use simple GET for small files, buffered for large
    def read(path : Path | String) : String
      key = normalize_key(path)

      # Check file size first
      size = @client.get_object_size(key)
      raise File::NotFoundError.new("Not found", file: path.to_s) unless size

      # For small files (< 1MB), use simple GET to avoid Range GET overhead
      # For large files, use default buffered approach to avoid loading everything into memory
      if size < 1024 * 1024
        response = @client.get_object(key)
        response.body
      else
        super
      end
    end

    # Optimized write for small content - bypass IO buffering overhead
    def write(path : Path | String, content, mode = "w") : Nil
      key = normalize_key(path)

      # For small string/bytes content, use direct PUT to avoid IO overhead
      case content
      when String
        if content.bytesize < 5 * 1024 * 1024 # < 5MB
          @client.put_object(key, IO::Memory.new(content))
          return
        end
      when Bytes
        if content.size < 5 * 1024 * 1024 # < 5MB
          @client.put_object(key, IO::Memory.new(content))
          return
        end
      end

      # For large content or IO, use default buffered approach
      super
    end

    # Optimized copy using server-side COPY operation
    def copy(src : Path | String, dst : Path | String) : Nil
      src_key = normalize_key(src)
      dst_key = normalize_key(dst)

      # Use S3 server-side copy - single HTTP request, no download/upload
      response = @client.copy_object(src_key, dst_key)
      raise File::Error.new("Failed to copy file", file: src.to_s) unless response.status_code == 200
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_key(old_path)
      new_key = normalize_key(new_path)

      # S3 has no rename - must copy then delete (not atomic)
      response = @client.copy_object(old_key, new_key)
      raise File::Error.new("Failed to copy file", file: old_path.to_s) unless response.status_code == 200

      response = @client.delete_object(old_key)
      raise File::Error.new("Failed to delete old file", file: old_path.to_s) unless response.status_code == 204
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      raise NotImplementedError.new("chmod not supported on S3") unless @store_metadata

      key = normalize_key(path)
      metadata = {"vfs-permissions" => permissions.value.to_s}

      # Copy object to itself with updated metadata
      response = @client.copy_object(key, key, metadata)
      raise File::Error.new("Failed to update permissions", file: path.to_s) unless response.status_code == 200
    end

    def chown(path : Path | String, uid : Int, gid : Int) : Nil
      raise NotImplementedError.new("chown not supported on S3")
    end

    def utime(path : Path | String, atime : Time, mtime : Time) : Nil
      raise NotImplementedError.new("utime not supported on S3") unless @store_metadata

      key = normalize_key(path)
      metadata = {
        "vfs-atime" => atime.to_unix.to_s,
        "vfs-mtime" => mtime.to_unix.to_s,
      }

      # Copy object to itself with updated metadata
      response = @client.copy_object(key, key, metadata)
      raise File::Error.new("Failed to update times", file: path.to_s) unless response.status_code == 200
    end

    def link(old_path : Path | String, new_path : Path | String) : Nil
      raise NotImplementedError.new("Hard links not supported on S3")
    end

    def symlink(old_path : Path | String, new_path : Path | String) : Nil
      raise NotImplementedError.new("Symbolic links not supported on S3")
    end

    def readlink(path : Path | String) : String
      raise NotImplementedError.new("Symbolic links not supported on S3")
    end

    def mkdir(path : Path | String, mode : File::Permissions) : Nil
      # Create zero-byte folder marker
      key = normalize_key(path).chomp("/") + "/"
      empty_io = IO::Memory.new("")
      response = @client.put_object(key, empty_io)
      raise File::Error.new("Failed to create directory", file: path.to_s) unless response.status_code == 200
    end

    # Optimized mkdir_p for S3 - skips existence checks since PUT is idempotent
    def mkdir_p(path : Path | String, mode : File::Permissions = File::Permissions.new(0o777)) : Nil
      path_obj = Path.new(path)
      parts = [] of String

      # Build list of all parent directories
      current = path_obj
      while current.to_s != "." && current.to_s != "/"
        parts << current.to_s
        current = current.parent || Path.new(".")
      end

      # Create all directories from root to leaf (no existence checks)
      parts.reverse_each do |dir_path|
        key = normalize_key(dir_path).chomp("/") + "/"
        empty_io = IO::Memory.new("")
        @client.put_object(key, empty_io)
        # Ignore errors - PUT empty object is idempotent
      end
    end

    def rmdir(path : Path | String) : Nil
      key = normalize_key(path).chomp("/") + "/"

      # Check if directory is empty
      unless count_children(key.chomp("/")).empty?
        raise File::Error.new("Directory not empty", file: path.to_s)
      end

      response = @client.delete_object(key)
      raise File::Error.new("Failed to remove directory", file: path.to_s) unless response.status_code == 204
    end

    def entries(path : Path | String) : Array(String)
      prefix = normalize_key(path).chomp("/")
      prefix = prefix.empty? ? "" : prefix + "/"

      response = @client.list_objects(prefix: prefix, delimiter: "/")
      raise File::Error.new("Failed to list directory", file: path.to_s) unless response.status_code == 200

      results = [".", ".."]

      # Parse XML response - use local-name() to handle namespaces
      doc = XML.parse(response.body)

      # Add files (Contents elements)
      doc.xpath_nodes("//*[local-name()='Contents']/*[local-name()='Key']").each do |node|
        full_key = node.text
        next if full_key == prefix # Skip the prefix itself
        relative = full_key[prefix.size..]
        name = relative.split('/', 2).first
        results << name unless results.includes?(name)
      end

      # Add directories (CommonPrefixes elements)
      doc.xpath_nodes("//*[local-name()='CommonPrefixes']/*[local-name()='Prefix']").each do |node|
        full_prefix = node.text
        relative = full_prefix[prefix.size..]
        name = relative.chomp("/").split('/', 2).first
        results << name unless results.includes?(name)
      end

      results.uniq
    end

    def temp_directory : String
      "/tmp" # Virtual temp directory in S3
    end

    # === HELPERS ===

    private def normalize_key(path : Path | String) : String
      # Normalize path to handle //, ., .. and remove leading /
      # S3 keys don't start with /
      Path.new(path).normalize.to_s.lstrip('/')
    end

    # Override default directory? implementation with S3-specific logic
    def directory?(key : String) : Bool
      # Root always exists
      normalized = normalize_key(key)
      return true if normalized.empty? || normalized == "/"

      # Check if any objects exist with this prefix
      prefix = normalized.chomp("/") + "/"
      response = @client.list_objects(prefix: prefix, delimiter: "/", max_keys: 1)
      return false unless response.status_code == 200

      doc = XML.parse(response.body)

      # Check if there are any Contents or CommonPrefixes - use local-name() for namespaces
      has_contents = !doc.xpath_nodes("//*[local-name()='Contents']").empty?
      has_prefixes = !doc.xpath_nodes("//*[local-name()='CommonPrefixes']").empty?

      has_contents || has_prefixes
    end

    # Helper method to count children - not part of Provider interface
    def count_children(key : String) : Array(String)
      prefix = key.chomp("/")
      prefix = prefix.empty? ? "" : prefix + "/"

      response = @client.list_objects(prefix: prefix, delimiter: "/")
      return [] of String unless response.status_code == 200

      results = [] of String

      # Parse XML response - use local-name() to handle namespaces
      doc = XML.parse(response.body)

      # Count files
      doc.xpath_nodes("//*[local-name()='Contents']/*[local-name()='Key']").each do |node|
        full_key = node.text
        next if full_key == prefix
        results << full_key
      end

      # Count directories
      doc.xpath_nodes("//*[local-name()='CommonPrefixes']/*[local-name()='Prefix']").each do |node|
        results << node.text
      end

      results
    end

    private def parse_time(time_str : String?) : Time
      return Time.utc unless time_str

      # Parse RFC 2822 format used by S3
      Time.parse_rfc2822(time_str)
    rescue
      Time.utc
    end

    private def parse_permissions(perms_str : String?) : File::Permissions
      return File::Permissions.new(0o644) unless perms_str

      File::Permissions.new(perms_str.to_i)
    rescue
      File::Permissions.new(0o644)
    end
  end
end
