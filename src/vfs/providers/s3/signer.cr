require "openssl/hmac"
require "digest/sha256"
require "uri"

# :nodoc:
module VFS::S3
  # AWS Signature Version 4 signing implementation
  # https://docs.aws.amazon.com/general/latest/gr/signature-version-4.html
  class Signer
    def initialize(@access_key : String, @secret_key : String, @region : String)
    end

    # Sign an HTTP request with AWS Signature V4
    def sign(request : HTTP::Request, service : String = "s3", payload : String = "") : HTTP::Request
      now = Time.utc
      amz_date = now.to_s("%Y%m%dT%H%M%SZ")
      date_stamp = now.to_s("%Y%m%d")

      # Add required Host header (including non-default port if present)
      unless request.headers.has_key?("Host")
        uri = URI.parse(request.resource)
        if host = uri.host
          request.headers["Host"] = format_host_header(host, uri.port, uri.scheme)
        end
      end
      request.headers["X-Amz-Date"] = amz_date

      payload_hash = sha256_hex(payload)
      request.headers["X-Amz-Content-Sha256"] = payload_hash

      canonical_request = create_canonical_request(request, payload_hash)

      credential_scope = "#{date_stamp}/#{@region}/#{service}/aws4_request"
      string_to_sign = create_string_to_sign(amz_date, credential_scope, canonical_request)

      signing_key = get_signature_key(date_stamp, @region, service)
      signature = OpenSSL::HMAC.hexdigest(OpenSSL::Algorithm::SHA256, signing_key, string_to_sign)

      signed_headers = get_signed_headers(request)
      authorization = "AWS4-HMAC-SHA256 Credential=#{@access_key}/#{credential_scope}, SignedHeaders=#{signed_headers}, Signature=#{signature}"
      request.headers["Authorization"] = authorization

      request
    end

    private def format_host_header(host : String, port : Int32?, scheme : String?) : String
      if port && !default_port?(scheme, port)
        "#{host}:#{port}"
      else
        host
      end
    end

    private def default_port?(scheme : String?, port : Int32) : Bool
      (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
    end

    private def create_canonical_request(request : HTTP::Request, payload_hash : String) : String
      method = request.method
      canonical_uri = canonical_uri(request.resource)
      canonical_query = canonical_query_string(request.query_params)
      canonical_headers = canonical_headers(request)
      signed_headers = get_signed_headers(request)

      "#{method}\n#{canonical_uri}\n#{canonical_query}\n#{canonical_headers}\n#{signed_headers}\n#{payload_hash}"
    end

    private def create_string_to_sign(amz_date : String, credential_scope : String, canonical_request : String) : String
      hashed_canonical_request = sha256_hex(canonical_request)
      "AWS4-HMAC-SHA256\n#{amz_date}\n#{credential_scope}\n#{hashed_canonical_request}"
    end

    private def canonical_uri(resource : String) : String
      uri = URI.parse(resource)
      path = uri.path || "/"
      path = "/" if path.empty?

      # Decode first to avoid double-encoding pre-encoded segments, then RFC 3986 encode
      path.split('/').map do |segment|
        decoded = begin
          URI.decode(segment)
        rescue
          segment
        end
        rfc3986_encode(decoded)
      end.join('/')
    end

    private def canonical_query_string(params : HTTP::Params?) : String
      return "" unless params

      pairs = [] of Tuple(String, String)
      params.each do |key, value|
        pairs << {rfc3986_encode(key), rfc3986_encode(value)}
      end
      pairs.sort!
      pairs.map { |(k, v)| "#{k}=#{v}" }.join('&')
    end

    # RFC 3986 unreserved characters: A-Z a-z 0-9 - _ . ~
    # Spaces encode as %20 (never '+'), hex digits are uppercase.
    private def rfc3986_encode(str : String) : String
      String.build(str.bytesize) do |io|
        str.each_byte do |byte|
          if (byte >= 'A'.ord && byte <= 'Z'.ord) ||
             (byte >= 'a'.ord && byte <= 'z'.ord) ||
             (byte >= '0'.ord && byte <= '9'.ord) ||
             byte == '-'.ord || byte == '_'.ord || byte == '.'.ord || byte == '~'.ord
            io.write_byte(byte)
          else
            io << '%'
            io << HEX_CHARS[byte >> 4]
            io << HEX_CHARS[byte & 0x0F]
          end
        end
      end
    end

    HEX_CHARS = "0123456789ABCDEF"

    private def canonical_headers(request : HTTP::Request) : String
      headers = request.headers.to_h.map do |(name, values)|
        {name.downcase, values.is_a?(Array) ? values.join(',').strip : values.to_s.strip}
      end
      headers.sort_by!(&.[0])

      headers.map { |(name, value)| "#{name}:#{value}\n" }.join
    end

    private def get_signed_headers(request : HTTP::Request) : String
      keys = request.headers.to_h.keys.map(&.downcase)
      keys.sort!.join(';')
    end

    private def get_signature_key(date_stamp : String, region : String, service : String) : Bytes
      k_date = hmac_sha256("AWS4#{@secret_key}".to_slice, date_stamp)
      k_region = hmac_sha256(k_date, region)
      k_service = hmac_sha256(k_region, service)
      hmac_sha256(k_service, "aws4_request")
    end

    private def hmac_sha256(key : Bytes | String, data : String) : Bytes
      key_bytes = key.is_a?(String) ? key.to_slice : key
      OpenSSL::HMAC.digest(OpenSSL::Algorithm::SHA256, key_bytes, data)
    end

    private def sha256_hex(data : String) : String
      Digest::SHA256.hexdigest(data)
    end
  end
end
