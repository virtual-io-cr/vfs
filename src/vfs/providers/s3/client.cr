require "http/client"
require "uri"
require "xml"

module VFS::S3
  # S3 HTTP client with AWS V4 signing
  class Client
    @bucket : String
    @region : String
    @access_key : String
    @secret_key : String
    @endpoint : String
    @signer : Signer

    def initialize(
      @bucket : String,
      @region : String = "us-east-1",
      access_key : String? = nil,
      secret_key : String? = nil,
      endpoint : String? = nil,
    )
      # Use ENV vars if credentials not provided
      @access_key = access_key || ENV["AWS_ACCESS_KEY_ID"]? || ""
      @secret_key = secret_key || ENV["AWS_SECRET_ACCESS_KEY"]? || ""
      @endpoint = build_endpoint(@bucket, @region, endpoint)

      # Create signer
      @signer = Signer.new(@access_key, @secret_key, @region)

      raise ArgumentError.new("Missing AWS credentials") if @access_key.empty? || @secret_key.empty?
    end

    private def build_endpoint(bucket : String, region : String, endpoint : String?)
      # Build endpoint URL
      if endpoint
        # Custom endpoint (MinIO, DigitalOcean, etc.)
        # Check if bucket is already in the endpoint path
        uri = URI.parse(endpoint)
        path = uri.path || "/"

        if path.chomp("/").ends_with?("/#{bucket}") || path == "/#{bucket}"
          # Bucket already in endpoint - use as-is
          endpoint.chomp("/")
        else
          # Append bucket to endpoint
          "#{endpoint.chomp("/")}/#{bucket}"
        end
      else
        # AWS S3 - use virtual-hosted-style URLs
        "https://#{bucket}.s3.#{region}.amazonaws.com"
      end
    end

    # === BASIC OPERATIONS ===

    # GET object - full download
    def get_object(key : String) : HTTP::Client::Response
      uri = build_uri("/#{key}")
      request = HTTP::Request.new("GET", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host

      @signer.sign(request)
      execute_request(uri, request)
    end

    # GET object with Range header for partial reads
    def get_object_range(key : String, start_byte : Int64, end_byte : Int64) : HTTP::Client::Response
      uri = build_uri("/#{key}")
      request = HTTP::Request.new("GET", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host
      request.headers["Range"] = "bytes=#{start_byte}-#{end_byte}"

      @signer.sign(request)
      execute_request(uri, request)
    end

    # HEAD object to get size (returns nil if not found)
    def get_object_size(key : String) : Int64?
      response = head_object(key)
      return nil if response.status_code == 404
      response.headers["Content-Length"]?.try(&.to_i64)
    end

    # PUT object - upload content
    def put_object(key : String, body : IO, content_type : String? = nil, metadata : Hash(String, String)? = nil) : HTTP::Client::Response
      # Read body into memory to calculate content length and hash
      content = body.gets_to_end

      uri = build_uri("/#{key}")
      request = HTTP::Request.new("PUT", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host
      request.headers["Content-Length"] = content.bytesize.to_s
      request.headers["Content-Type"] = content_type if content_type

      # Add metadata headers
      if metadata
        metadata.each do |k, v|
          request.headers["x-amz-meta-#{k}"] = v
        end
      end

      @signer.sign(request, payload: content)
      request.body = content

      execute_request(uri, request)
    end

    # HEAD object - get metadata
    def head_object(key : String) : HTTP::Client::Response
      uri = build_uri("/#{key}")
      request = HTTP::Request.new("HEAD", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host

      @signer.sign(request)
      execute_request(uri, request)
    end

    # DELETE object
    def delete_object(key : String) : HTTP::Client::Response
      uri = build_uri("/#{key}")
      request = HTTP::Request.new("DELETE", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host

      @signer.sign(request)
      execute_request(uri, request)
    end

    # COPY object (server-side copy)
    def copy_object(source_key : String, dest_key : String, metadata : Hash(String, String)? = nil) : HTTP::Client::Response
      uri = build_uri("/#{dest_key}")
      request = HTTP::Request.new("PUT", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host
      # x-amz-copy-source always needs bucket name
      request.headers["x-amz-copy-source"] = "/#{@bucket}/#{source_key}"

      # Add metadata headers
      if metadata
        request.headers["x-amz-metadata-directive"] = "REPLACE"
        metadata.each do |k, v|
          request.headers["x-amz-meta-#{k}"] = v
        end
      end

      @signer.sign(request)
      execute_request(uri, request)
    end

    # LIST objects with prefix and delimiter
    def list_objects(prefix : String? = nil, delimiter : String? = nil, max_keys : Int32? = nil) : HTTP::Client::Response
      params = HTTP::Params.new
      params["list-type"] = "2" # Use ListObjectsV2
      params["prefix"] = prefix if prefix
      params["delimiter"] = delimiter if delimiter
      params["max-keys"] = max_keys.to_s if max_keys

      uri = build_uri("/", params)
      request = HTTP::Request.new("GET", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host

      @signer.sign(request)
      execute_request(uri, request)
    end

    # === MULTIPART UPLOAD ===

    # Initiate multipart upload - returns upload_id
    def initiate_multipart(key : String, content_type : String? = nil, metadata : Hash(String, String)? = nil) : String
      params = HTTP::Params.new
      params["uploads"] = ""

      uri = build_uri("/#{key}", params)
      request = HTTP::Request.new("POST", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host
      request.headers["Content-Type"] = content_type if content_type

      # Add metadata headers
      if metadata
        metadata.each do |k, v|
          request.headers["x-amz-meta-#{k}"] = v
        end
      end

      @signer.sign(request)
      response = execute_request(uri, request)

      unless response.status_code == 200
        error_msg = extract_s3_error(response)
        raise "Failed to initiate multipart upload: #{response.status_code} - #{error_msg}"
      end

      # Parse XML response to extract UploadId
      # Use local-name() to handle XML namespaces
      doc = XML.parse(response.body)
      upload_id_node = doc.xpath_node("//*[local-name()='UploadId']")
      raise "UploadId not found in response" unless upload_id_node

      upload_id_node.text
    end

    # Upload a part - returns ETag
    def upload_part(key : String, upload_id : String, part_number : Int32, body : IO) : String
      # Read body into memory
      content = body.gets_to_end

      params = HTTP::Params.new
      params["partNumber"] = part_number.to_s
      params["uploadId"] = upload_id

      uri = build_uri("/#{key}", params)
      request = HTTP::Request.new("PUT", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host
      request.headers["Content-Length"] = content.bytesize.to_s

      @signer.sign(request, payload: content)
      request.body = content

      response = execute_request(uri, request)
      raise "Failed to upload part: #{response.status_code}" unless response.status_code == 200

      etag = response.headers["ETag"]?
      raise "ETag not found in response" unless etag

      etag
    end

    # Upload part copy (server-side copy of byte range) - returns ETag
    def upload_part_copy(
      dest_key : String,
      upload_id : String,
      part_number : Int32,
      source_key : String,
      start_byte : Int64,
      end_byte : Int64,
    ) : String
      params = HTTP::Params.new
      params["partNumber"] = part_number.to_s
      params["uploadId"] = upload_id

      uri = build_uri("/#{dest_key}", params)
      request = HTTP::Request.new("PUT", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host
      request.headers["x-amz-copy-source"] = "/#{@bucket}/#{source_key}"
      request.headers["x-amz-copy-source-range"] = "bytes=#{start_byte}-#{end_byte}"

      @signer.sign(request)
      response = execute_request(uri, request)

      raise "Failed to upload part copy: #{response.status_code}" unless response.status_code == 200

      # Parse XML response to extract ETag
      # Use local-name() to handle XML namespaces
      doc = XML.parse(response.body)
      etag_node = doc.xpath_node("//*[local-name()='ETag']")
      raise "ETag not found in response" unless etag_node

      etag_node.text
    end

    # Complete multipart upload
    def complete_multipart(
      key : String,
      upload_id : String,
      parts : Array(NamedTuple(part_number: Int32, etag: String)),
    ) : HTTP::Client::Response
      params = HTTP::Params.new
      params["uploadId"] = upload_id

      # Build XML body
      xml_parts = parts.map do |part|
        "<Part><PartNumber>#{part[:part_number]}</PartNumber><ETag>#{part[:etag]}</ETag></Part>"
      end.join

      body = "<CompleteMultipartUpload>#{xml_parts}</CompleteMultipartUpload>"

      uri = build_uri("/#{key}", params)
      request = HTTP::Request.new("POST", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host
      request.headers["Content-Type"] = "application/xml"
      request.headers["Content-Length"] = body.bytesize.to_s

      @signer.sign(request, payload: body)
      request.body = body

      response = execute_request(uri, request)
      unless response.status_code == 200
        error_msg = extract_s3_error(response)
        raise "Failed to complete multipart upload: #{response.status_code} - #{error_msg}"
      end

      response
    end

    # Abort multipart upload
    def abort_multipart(key : String, upload_id : String) : HTTP::Client::Response
      params = HTTP::Params.new
      params["uploadId"] = upload_id

      uri = build_uri("/#{key}", params)
      request = HTTP::Request.new("DELETE", uri.to_s)
      host = uri.host || raise "Invalid URI: missing host"
      request.headers["Host"] = host

      @signer.sign(request)
      execute_request(uri, request)
    end

    # === HELPERS ===

    private def build_uri(path : String, params : HTTP::Params? = nil) : URI
      # Endpoint already includes bucket in the path for both AWS and custom endpoints
      uri_str = "#{@endpoint}#{path}"

      if params && !params.empty?
        uri_str += "?#{params}"
      end

      URI.parse(uri_str)
    end

    private def extract_s3_error(response : HTTP::Client::Response) : String
      return response.body if response.body.empty?

      begin
        doc = XML.parse(response.body)
        # Use local-name() to handle XML namespaces
        code_node = doc.xpath_node("//*[local-name()='Code']")
        message_node = doc.xpath_node("//*[local-name()='Message']")
        if code_node && message_node
          return "#{code_node.text}: #{message_node.text}"
        end
      rescue
        # If XML parsing fails, return raw body
      end

      response.body
    end

    private def execute_request(uri : URI, request : HTTP::Request) : HTTP::Client::Response
      # Extract scheme, host, and port from URI
      host = uri.host || raise "Invalid URI: missing host"
      port = uri.port
      tls = uri.scheme == "https"

      # Request path should be relative (not full URI)
      path = uri.path || "/"
      path += "?#{uri.query}" if uri.query

      # Create new request with relative path
      new_request = HTTP::Request.new(request.method, path, request.headers, request.body)

      HTTP::Client.new(host, port, tls) do |client|
        client.connect_timeout = 10.seconds
        # No read timeout - large uploads may take time to process
        client.exec(new_request)
      end
    end
  end
end
