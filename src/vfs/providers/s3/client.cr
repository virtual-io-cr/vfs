require "http/client"
require "uri"
require "xml"

# :nodoc:
module VFS::S3
  # S3 HTTP client with AWS V4 signing and keep-alive connection pooling via Channel(HTTP::Client).
  class Client
    property connect_timeout : Time::Span = 10.seconds
    property read_timeout : Time::Span? = 60.seconds
    property write_timeout : Time::Span? = 60.seconds

    @bucket : String
    @region : String
    @access_key : String
    @secret_key : String
    @endpoint : String
    @signer : Signer
    @pool : Channel(HTTP::Client)
    @closed : Atomic(Bool)

    def initialize(
      @bucket : String,
      @region : String = "us-east-1",
      access_key : String? = nil,
      secret_key : String? = nil,
      endpoint : String? = nil,
      @connect_timeout : Time::Span = 10.seconds,
      @read_timeout : Time::Span? = 60.seconds,
      @write_timeout : Time::Span? = 60.seconds,
      pool_size : Int32 = 8,
    )
      @access_key = access_key || ENV["AWS_ACCESS_KEY_ID"]? || ""
      @secret_key = secret_key || ENV["AWS_SECRET_ACCESS_KEY"]? || ""
      @endpoint = build_endpoint(@bucket, @region, endpoint)
      @signer = Signer.new(@access_key, @secret_key, @region)
      @pool = Channel(HTTP::Client).new(Math.max(1, pool_size))
      @closed = Atomic(Bool).new(false)

      raise ArgumentError.new("Missing AWS credentials") if @access_key.empty? || @secret_key.empty?
    end

    def close : Nil
      return if @closed.swap(true)
      loop do
        select
        when client = @pool.receive
          client.close rescue nil
        else
          break
        end
      end
    end

    private def build_endpoint(bucket : String, region : String, endpoint : String?)
      if endpoint
        uri = URI.parse(endpoint)
        path = uri.path || "/"

        if path.chomp("/").ends_with?("/#{bucket}") || path == "/#{bucket}"
          endpoint.chomp("/")
        else
          "#{endpoint.chomp("/")}/#{URI.encode_path_segment(bucket)}"
        end
      else
        "https://#{bucket}.s3.#{region}.amazonaws.com"
      end
    end

    # === BASIC OPERATIONS ===

    def get_object(key : String) : HTTP::Client::Response
      uri = build_uri("/#{encode_key(key)}")
      request = HTTP::Request.new("GET", uri.to_s)
      request.headers["Host"] = host_header(uri)

      @signer.sign(request)
      execute_request(uri, request)
    end

    def get_object_range(key : String, start_byte : Int64, end_byte : Int64) : HTTP::Client::Response
      uri = build_uri("/#{encode_key(key)}")
      request = HTTP::Request.new("GET", uri.to_s)
      request.headers["Host"] = host_header(uri)
      request.headers["Range"] = "bytes=#{start_byte}-#{end_byte}"

      @signer.sign(request)
      execute_request(uri, request)
    end

    # HEAD object to get size (returns nil if 404, raises on other non-2xx errors)
    def get_object_size(key : String) : Int64?
      response = head_object(key)
      return if response.status_code == 404
      unless (200..299).includes?(response.status_code)
        raise IO::Error.new("S3 HEAD failed (#{response.status_code}): #{extract_s3_error(response)}")
      end
      response.headers["Content-Length"]?.try(&.to_i64)
    end

    def put_object(key : String, body : IO, content_type : String? = nil, metadata : Hash(String, String)? = nil) : HTTP::Client::Response
      content = body.gets_to_end

      uri = build_uri("/#{encode_key(key)}")
      request = HTTP::Request.new("PUT", uri.to_s)
      request.headers["Host"] = host_header(uri)
      request.headers["Content-Length"] = content.bytesize.to_s
      if content_type
        validate_header_value!("Content-Type", content_type)
        request.headers["Content-Type"] = content_type
      end

      apply_metadata_headers!(request, metadata)

      @signer.sign(request, payload: content)
      request.body = content

      execute_request(uri, request)
    end

    def head_object(key : String) : HTTP::Client::Response
      uri = build_uri("/#{encode_key(key)}")
      request = HTTP::Request.new("HEAD", uri.to_s)
      request.headers["Host"] = host_header(uri)

      @signer.sign(request)
      execute_request(uri, request)
    end

    def delete_object(key : String) : HTTP::Client::Response
      uri = build_uri("/#{encode_key(key)}")
      request = HTTP::Request.new("DELETE", uri.to_s)
      request.headers["Host"] = host_header(uri)

      @signer.sign(request)
      execute_request(uri, request)
    end

    def copy_object(source_key : String, dest_key : String, metadata : Hash(String, String)? = nil) : HTTP::Client::Response
      uri = build_uri("/#{encode_key(dest_key)}")
      request = HTTP::Request.new("PUT", uri.to_s)
      request.headers["Host"] = host_header(uri)
      request.headers["x-amz-copy-source"] = "/#{URI.encode_path_segment(@bucket)}/#{encode_key(source_key)}"

      if metadata
        request.headers["x-amz-metadata-directive"] = "REPLACE"
        apply_metadata_headers!(request, metadata)
      end

      @signer.sign(request)
      execute_request(uri, request)
    end

    def list_objects(
      prefix : String? = nil,
      delimiter : String? = nil,
      max_keys : Int32? = nil,
      continuation_token : String? = nil,
    ) : HTTP::Client::Response
      params = HTTP::Params.new
      params["list-type"] = "2"
      params["prefix"] = prefix if prefix
      params["delimiter"] = delimiter if delimiter
      params["max-keys"] = max_keys.to_s if max_keys
      params["continuation-token"] = continuation_token if continuation_token

      uri = build_uri("/", params)
      request = HTTP::Request.new("GET", uri.to_s)
      request.headers["Host"] = host_header(uri)

      @signer.sign(request)
      execute_request(uri, request)
    end

    # === MULTIPART UPLOAD ===

    def initiate_multipart(key : String, content_type : String? = nil, metadata : Hash(String, String)? = nil) : String
      params = HTTP::Params.new
      params["uploads"] = ""

      uri = build_uri("/#{encode_key(key)}", params)
      request = HTTP::Request.new("POST", uri.to_s)
      request.headers["Host"] = host_header(uri)
      if content_type
        validate_header_value!("Content-Type", content_type)
        request.headers["Content-Type"] = content_type
      end

      apply_metadata_headers!(request, metadata)

      @signer.sign(request)
      response = execute_request(uri, request)

      unless response.status_code == 200
        error_msg = extract_s3_error(response)
        raise IO::Error.new("Failed to initiate multipart upload: #{response.status_code} - #{error_msg}")
      end

      doc = XML.parse(response.body)
      upload_id_node = doc.xpath_node("//*[local-name()='UploadId']")
      raise IO::Error.new("UploadId not found in response") unless upload_id_node

      upload_id_node.text
    end

    def upload_part(key : String, upload_id : String, part_number : Int32, body : IO) : String
      content = body.gets_to_end

      params = HTTP::Params.new
      params["partNumber"] = part_number.to_s
      params["uploadId"] = upload_id

      uri = build_uri("/#{encode_key(key)}", params)
      request = HTTP::Request.new("PUT", uri.to_s)
      request.headers["Host"] = host_header(uri)
      request.headers["Content-Length"] = content.bytesize.to_s

      @signer.sign(request, payload: content)
      request.body = content

      response = execute_request(uri, request)
      unless response.status_code == 200
        raise IO::Error.new("Failed to upload part: #{response.status_code} - #{extract_s3_error(response)}")
      end

      etag = response.headers["ETag"]?
      raise IO::Error.new("ETag not found in response") unless etag

      etag
    end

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

      uri = build_uri("/#{encode_key(dest_key)}", params)
      request = HTTP::Request.new("PUT", uri.to_s)
      request.headers["Host"] = host_header(uri)
      request.headers["x-amz-copy-source"] = "/#{URI.encode_path_segment(@bucket)}/#{encode_key(source_key)}"
      request.headers["x-amz-copy-source-range"] = "bytes=#{start_byte}-#{end_byte}"

      @signer.sign(request)
      response = execute_request(uri, request)

      unless response.status_code == 200
        raise IO::Error.new("Failed to upload part copy: #{response.status_code} - #{extract_s3_error(response)}")
      end

      doc = XML.parse(response.body)
      etag_node = doc.xpath_node("//*[local-name()='ETag']")
      raise IO::Error.new("ETag not found in response") unless etag_node

      etag_node.text
    end

    def complete_multipart(
      key : String,
      upload_id : String,
      parts : Array(NamedTuple(part_number: Int32, etag: String)),
    ) : HTTP::Client::Response
      params = HTTP::Params.new
      params["uploadId"] = upload_id

      body = XML.build do |xml|
        xml.element("CompleteMultipartUpload") do
          parts.each do |part|
            xml.element("Part") do
              xml.element("PartNumber") { xml.text(part[:part_number].to_s) }
              xml.element("ETag") { xml.text(part[:etag]) }
            end
          end
        end
      end

      uri = build_uri("/#{encode_key(key)}", params)
      request = HTTP::Request.new("POST", uri.to_s)
      request.headers["Host"] = host_header(uri)
      request.headers["Content-Type"] = "application/xml"
      request.headers["Content-Length"] = body.bytesize.to_s

      @signer.sign(request, payload: body)
      request.body = body

      response = execute_request(uri, request)
      unless response.status_code == 200
        error_msg = extract_s3_error(response)
        raise IO::Error.new("Failed to complete multipart upload: #{response.status_code} - #{error_msg}")
      end

      response
    end

    def abort_multipart(key : String, upload_id : String) : HTTP::Client::Response
      params = HTTP::Params.new
      params["uploadId"] = upload_id

      uri = build_uri("/#{encode_key(key)}", params)
      request = HTTP::Request.new("DELETE", uri.to_s)
      request.headers["Host"] = host_header(uri)

      @signer.sign(request)
      execute_request(uri, request)
    end

    # === HELPERS ===

    private def encode_key(key : String) : String
      key.split('/').map { |seg| URI.encode_path_segment(seg) }.join('/')
    end

    private def host_header(uri : URI) : String
      host = uri.host || raise "Invalid URI: missing host"
      port = uri.port
      if port && !((uri.scheme == "https" && port == 443) || (uri.scheme == "http" && port == 80))
        "#{host}:#{port}"
      else
        host
      end
    end

    private def validate_header_value!(name : String, value : String) : Nil
      if name.includes?('\r') || name.includes?('\n') || value.includes?('\r') || value.includes?('\n')
        raise ArgumentError.new("CRLF characters are not allowed in header '#{name}'")
      end
    end

    private def apply_metadata_headers!(request : HTTP::Request, metadata : Hash(String, String)?) : Nil
      return unless metadata
      metadata.each do |k, v|
        validate_header_value!(k, v)
        request.headers["x-amz-meta-#{k}"] = v
      end
    end

    private def build_uri(path : String, params : HTTP::Params? = nil) : URI
      uri_str = "#{@endpoint}#{path}"

      if params && !params.empty?
        uri_str += "?#{params}"
      end

      URI.parse(uri_str)
    end

    def extract_s3_error(response : HTTP::Client::Response) : String
      return response.body if response.body.empty?

      begin
        doc = XML.parse(response.body)
        code_node = doc.xpath_node("//*[local-name()='Code']")
        message_node = doc.xpath_node("//*[local-name()='Message']")
        if code_node && message_node
          return "#{code_node.text}: #{message_node.text}"
        end
      rescue
      end

      response.body
    end

    private def create_http_client(host : String, port : Int32?, tls : Bool) : HTTP::Client
      client = HTTP::Client.new(host, port, tls)
      client.connect_timeout = @connect_timeout
      if rt = @read_timeout
        client.read_timeout = rt
      end
      if wt = @write_timeout
        client.write_timeout = wt
      end
      client
    end

    private def checkout_client(host : String, port : Int32?, tls : Bool) : {HTTP::Client, Bool}
      select
      when client = @pool.receive
        return {client, true}
      else
      end
      {create_http_client(host, port, tls), false}
    end

    private def checkin_client(client : HTTP::Client) : Nil
      if @closed.get
        client.close rescue nil
        return
      end

      select
      when @pool.send(client)
      else
        client.close rescue nil
      end
    end

    private def execute_request(uri : URI, request : HTTP::Request) : HTTP::Client::Response
      host = uri.host || raise "Invalid URI: missing host"
      port = uri.port
      tls = uri.scheme == "https"

      path = uri.path || "/"
      path += "?#{uri.query}" if uri.query

      new_request = HTTP::Request.new(request.method, path, request.headers, request.body)

      client, from_pool = checkout_client(host, port, tls)
      begin
        response = client.exec(new_request)
        if response.keep_alive?
          checkin_client(client)
        else
          client.close rescue nil
        end
        response
      rescue ex : IO::Error
        client.close rescue nil
        # If a pooled keep-alive connection went stale, retry once on a fresh connection
        if from_pool
          fresh = create_http_client(host, port, tls)
          begin
            response = fresh.exec(new_request)
            if response.keep_alive?
              checkin_client(fresh)
            else
              fresh.close rescue nil
            end
            return response
          rescue error
            fresh.close rescue nil
            raise error
          end
        end
        raise ex
      rescue ex
        client.close rescue nil
        raise ex
      end
    end
  end
end
