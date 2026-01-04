require "openssl/hmac"
require "digest/sha256"

module VFS::S3
  # AWS Signature Version 4 signing implementation
  # https://docs.aws.amazon.com/general/latest/gr/signature-version-4.html
  class Signer
    def initialize(@access_key : String, @secret_key : String, @region : String)
    end

    # Sign an HTTP request with AWS Signature V4
    def sign(request : HTTP::Request, service : String = "s3", payload : String = "") : HTTP::Request
      # Current timestamp in ISO8601 format
      now = Time.utc
      amz_date = now.to_s("%Y%m%dT%H%M%SZ")
      date_stamp = now.to_s("%Y%m%d")

      # Add required headers
      request.headers["Host"] ||= request.resource.split('/')[2]? || ""
      request.headers["X-Amz-Date"] = amz_date

      # Calculate payload hash
      payload_hash = sha256_hex(payload)
      request.headers["X-Amz-Content-Sha256"] = payload_hash

      # Step 1: Create canonical request
      canonical_request = create_canonical_request(request, payload_hash)

      # Step 2: Create string to sign
      credential_scope = "#{date_stamp}/#{@region}/#{service}/aws4_request"
      string_to_sign = create_string_to_sign(amz_date, credential_scope, canonical_request)

      # Step 3: Calculate signature
      signing_key = get_signature_key(date_stamp, @region, service)
      signature = OpenSSL::HMAC.hexdigest(OpenSSL::Algorithm::SHA256, signing_key, string_to_sign)

      # Step 4: Add authorization header
      signed_headers = get_signed_headers(request)
      authorization = "AWS4-HMAC-SHA256 Credential=#{@access_key}/#{credential_scope}, SignedHeaders=#{signed_headers}, Signature=#{signature}"
      request.headers["Authorization"] = authorization

      request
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
      # Extract path from resource, URI encode it
      uri = URI.parse(resource)
      path = uri.path || "/"
      path = "/" if path.empty?

      # URI encode each segment
      path.split('/').map { |segment| URI.encode_path_segment(segment) }.join('/')
    end

    private def canonical_query_string(params : HTTP::Params?) : String
      return "" unless params

      # Sort parameters by key, URI encode both keys and values
      sorted = params.to_h.to_a.sort_by(&.[0])
      sorted.flat_map do |(key, values)|
        values = [values] unless values.is_a?(Array)
        values.map do |value|
          "#{URI.encode_www_form(key)}=#{URI.encode_www_form(value)}"
        end
      end.join('&')
    end

    private def canonical_headers(request : HTTP::Request) : String
      # Get all headers, lowercase names, sort by name
      headers = request.headers.to_h.map do |(name, values)|
        {name.downcase, values.is_a?(Array) ? values.join(',').strip : values.to_s.strip}
      end
      headers.sort_by!(&.[0])

      headers.map { |(name, value)| "#{name}:#{value}\n" }.join
    end

    private def get_signed_headers(request : HTTP::Request) : String
      # Get all header names, lowercase, sort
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
