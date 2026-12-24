require "./s3/*"

module VFS
  # Amazon S3 and S3-compatible object storage provider (MinIO, RustFS, R2, etc.).
  #
  # Supports streaming Range GET reads, multipart uploads for large writes,
  # pooled keep-alive HTTP connections, configurable connect/read/write
  # timeouts, and optional `x-amz-meta-*` metadata storage (`#store_metadata=`)
  # for `chmod` and `utime`.
  #
  # ```
  # provider = VFS::S3Provider.new(
  #   bucket: "my-bucket",
  #   region: "us-east-1",
  #   endpoint: "http://localhost:9000",
  #   connect_timeout: 5.seconds,
  #   read_timeout: 30.seconds,
  #   write_timeout: 30.seconds,
  # )
  # vfs = VFS::FileSystem.new(provider)
  # vfs.file.write("hello.txt", "from s3")
  # provider.close
  # ```
  class S3Provider < Provider
    # When `true`, `chmod` and `utime` store permissions and timestamps in
    # `x-amz-meta-vfs-*` object headers. Defaults to `false`.
    property? store_metadata : Bool = false

    # Buffer size (in bytes) used for buffered Range GET reads. Defaults to 1 MiB.
    property read_buffer_size : Int32 = 1024 * 1024

    @client : S3::Client

    # Creates an `S3Provider` for `bucket` in `region`.
    #
    # Credentials default to `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`
    # when `access_key`/`secret_key` are omitted. Timeout options configure the
    # underlying pooled `HTTP::Client` connections.
    def initialize(
      bucket : String,
      region : String = "us-east-1",
      access_key : String? = nil,
      secret_key : String? = nil,
      endpoint : String? = nil,
      connect_timeout : Time::Span = 10.seconds,
      read_timeout : Time::Span? = 60.seconds,
      write_timeout : Time::Span? = 60.seconds,
    )
      @client = S3::Client.new(
        bucket,
        region,
        access_key,
        secret_key,
        endpoint,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
        write_timeout: write_timeout,
      )
    end

    # Closes all pooled keep-alive HTTP connections held by this provider.
    def close : Nil
      @client.close
    end

    def supports_permissions? : Bool
      store_metadata?
    end

    def supports_utime? : Bool
      store_metadata?
    end

    def delete_raises_on_missing? : Bool
      false
    end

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

      # Root or explicit directory path
      if key.empty? || key.ends_with?("/")
        return dir_file_info(key) if key.empty? || directory?(key)
        return
      end

      # Issue HEAD first to avoid an unnecessary ListObjectsV2 round-trip for files
      response = @client.head_object(key)
      if (200..299).includes?(response.status_code)
        size = response.headers["Content-Length"]?.try(&.to_i64) || 0_i64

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
      elsif response.status_code == 404
        # Fall back to checking if it's a virtual directory prefix
        return dir_file_info(key) if directory?(key)
        nil
      else
        raise File::Error.new("S3 HEAD failed (#{response.status_code}): #{@client.extract_s3_error(response)}", file: path.to_s)
      end
    end

    def delete_file(path : Path | String) : Nil
      key = normalize_key(path)
      response = @client.delete_object(key)
      unless response.status_code == 204 || response.status_code == 200
        raise File::Error.new("Failed to delete file (#{response.status_code}): #{@client.extract_s3_error(response)}", file: path.to_s)
      end
    end

    # Optimized read - use simple GET for small files, buffered for large
    def read(path : Path | String) : String
      key = normalize_key(path)

      size = @client.get_object_size(key)
      raise File::NotFoundError.new("Not found", file: path.to_s) unless size

      if size < 1024 * 1024
        response = @client.get_object(key)
        raise File::NotFoundError.new("Not found", file: path.to_s) if response.status_code == 404
        unless (200..299).includes?(response.status_code)
          raise File::Error.new("Failed to read file (#{response.status_code}): #{@client.extract_s3_error(response)}", file: path.to_s)
        end
        response.body
      else
        super
      end
    end

    # Optimized write for small content in write/truncate mode only
    def write(path : Path | String, content, mode = "w") : Nil
      key = normalize_key(path)

      if mode == "w" || mode == "wb"
        case content
        when String
          if content.bytesize < 5 * 1024 * 1024
            response = @client.put_object(key, IO::Memory.new(content))
            unless (200..299).includes?(response.status_code)
              raise File::Error.new("Failed to write file (#{response.status_code}): #{@client.extract_s3_error(response)}", file: path.to_s)
            end
            return
          end
        when Bytes
          if content.size < 5 * 1024 * 1024
            response = @client.put_object(key, IO::Memory.new(content))
            unless (200..299).includes?(response.status_code)
              raise File::Error.new("Failed to write file (#{response.status_code}): #{@client.extract_s3_error(response)}", file: path.to_s)
            end
            return
          end
        end
      end

      super
    end

    def copy(src : Path | String, dst : Path | String) : Nil
      src_key = normalize_key(src)
      dst_key = normalize_key(dst)
      return if src_key == dst_key

      response = @client.copy_object(src_key, dst_key)
      unless (200..299).includes?(response.status_code)
        raise File::Error.new("Failed to copy file (#{response.status_code}): #{@client.extract_s3_error(response)}", file: src.to_s)
      end
    end

    def rename(old_path : Path | String, new_path : Path | String) : Nil
      old_key = normalize_key(old_path)
      new_key = normalize_key(new_path)
      return if old_key == new_key

      response = @client.copy_object(old_key, new_key)
      unless (200..299).includes?(response.status_code)
        raise File::Error.new("Failed to copy file (#{response.status_code}): #{@client.extract_s3_error(response)}", file: old_path.to_s)
      end

      response = @client.delete_object(old_key)
      unless response.status_code == 204 || response.status_code == 200
        raise File::Error.new("Failed to delete old file (#{response.status_code}): #{@client.extract_s3_error(response)}", file: old_path.to_s)
      end
    end

    def chmod(path : Path | String, permissions : File::Permissions) : Nil
      raise NotImplementedError.new("chmod not supported on S3") unless @store_metadata

      key = normalize_key(path)
      metadata = {"vfs-permissions" => permissions.value.to_s}

      response = @client.copy_object(key, key, metadata)
      unless (200..299).includes?(response.status_code)
        raise File::Error.new("Failed to update permissions (#{response.status_code})", file: path.to_s)
      end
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

      response = @client.copy_object(key, key, metadata)
      unless (200..299).includes?(response.status_code)
        raise File::Error.new("Failed to update times (#{response.status_code})", file: path.to_s)
      end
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
      key = normalize_key(path).chomp("/") + "/"
      response = @client.put_object(key, IO::Memory.new(""))
      unless (200..299).includes?(response.status_code)
        raise File::Error.new("Failed to create directory (#{response.status_code})", file: path.to_s)
      end
    end

    def mkdir_p(path : Path | String, mode : File::Permissions = File::Permissions.new(0o777)) : Nil
      path_obj = Path.new(path)
      parts = [] of String

      current = path_obj
      while current.to_s != "." && current.to_s != "/"
        parts << current.to_s
        current = current.parent || Path.new(".")
      end

      parts.reverse_each do |dir_path|
        key = normalize_key(dir_path).chomp("/") + "/"
        response = @client.put_object(key, IO::Memory.new(""))
        unless (200..299).includes?(response.status_code)
          raise File::Error.new("Failed to create directory (#{response.status_code})", file: dir_path)
        end
      end
    end

    def rmdir(path : Path | String) : Nil
      key = normalize_key(path).chomp("/") + "/"

      unless count_children(key.chomp("/")).empty?
        raise File::Error.new("Directory not empty", file: path.to_s)
      end

      response = @client.delete_object(key)
      unless response.status_code == 204 || response.status_code == 200
        raise File::Error.new("Failed to remove directory (#{response.status_code})", file: path.to_s)
      end
    end

    def entries(path : Path | String) : Array(String)
      prefix = normalize_key(path).chomp("/")
      prefix = prefix.empty? ? "" : prefix + "/"

      seen = Set(String).new
      results = [".", ".."]
      continuation_token : String? = nil

      loop do
        response = @client.list_objects(prefix: prefix, delimiter: "/", continuation_token: continuation_token)
        unless (200..299).includes?(response.status_code)
          raise File::Error.new("Failed to list directory (#{response.status_code}): #{@client.extract_s3_error(response)}", file: path.to_s)
        end

        doc = XML.parse(response.body)

        doc.xpath_nodes("//*[local-name()='Contents']/*[local-name()='Key']").each do |node|
          full_key = node.text
          next if full_key == prefix
          relative = full_key[prefix.size..]
          name = relative.split('/', 2).first
          results << name if !name.empty? && seen.add?(name)
        end

        doc.xpath_nodes("//*[local-name()='CommonPrefixes']/*[local-name()='Prefix']").each do |node|
          full_prefix = node.text
          relative = full_prefix[prefix.size..]
          name = relative.chomp("/").split('/', 2).first
          results << name if !name.empty? && seen.add?(name)
        end

        is_truncated = doc.xpath_node("//*[local-name()='IsTruncated']").try(&.text) == "true"
        next_token = doc.xpath_node("//*[local-name()='NextContinuationToken']").try(&.text)
        break if !is_truncated || next_token.nil? || next_token.empty?
        continuation_token = next_token
      end

      results
    end

    def temp_directory : String
      "/tmp"
    end

    # === HELPERS ===

    private def dir_file_info(key : String) : VFS::FileInfo
      VFS::FileInfo.new(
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

    private def normalize_key(path : Path | String) : String
      str = path.to_s
      raise ArgumentError.new("Path contains null byte") if str.includes?('\0')
      Path.new(str).normalize.to_s.lstrip('/')
    end

    # Returns `true` if `key` corresponds to the bucket root or an S3 prefix
    # containing at least one object or common prefix.
    def directory?(key : String) : Bool
      normalized = normalize_key(key)
      return true if normalized.empty? || normalized == "/"

      prefix = normalized.chomp("/") + "/"
      response = @client.list_objects(prefix: prefix, delimiter: "/", max_keys: 1)
      return false unless (200..299).includes?(response.status_code)

      doc = XML.parse(response.body)
      has_contents = !doc.xpath_nodes("//*[local-name()='Contents']").empty?
      has_prefixes = !doc.xpath_nodes("//*[local-name()='CommonPrefixes']").empty?

      has_contents || has_prefixes
    end

    # :nodoc:
    def count_children(key : String) : Array(String)
      prefix = key.chomp("/")
      prefix = prefix.empty? ? "" : prefix + "/"

      results = [] of String
      continuation_token : String? = nil

      loop do
        response = @client.list_objects(prefix: prefix, delimiter: "/", continuation_token: continuation_token)
        unless (200..299).includes?(response.status_code)
          raise File::Error.new("Failed to list directory (#{response.status_code}): #{@client.extract_s3_error(response)}", file: key)
        end

        doc = XML.parse(response.body)

        doc.xpath_nodes("//*[local-name()='Contents']/*[local-name()='Key']").each do |node|
          full_key = node.text
          next if full_key == prefix
          results << full_key
        end

        doc.xpath_nodes("//*[local-name()='CommonPrefixes']/*[local-name()='Prefix']").each do |node|
          results << node.text
        end

        is_truncated = doc.xpath_node("//*[local-name()='IsTruncated']").try(&.text) == "true"
        next_token = doc.xpath_node("//*[local-name()='NextContinuationToken']").try(&.text)
        break if !is_truncated || next_token.nil? || next_token.empty?
        continuation_token = next_token
      end

      results
    end

    private def parse_time(time_str : String?) : Time
      return Time.utc unless time_str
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
