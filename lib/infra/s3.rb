# frozen_string_literal: true

require "digest"
require "net/http"
require "openssl"
require "time"
require "uri"

module Infra
  # The part of an S3-compatible bucket (Hetzner Object Storage) that infra needs: does the bucket exist, make it, set its CORS rules. Requests are
  # signed like editor/core/src/s3.ts does it (AWS Signature Version 4 in the query string, virtual-hosted style); no gem. `http` takes
  # (method, url, headers, body) and returns [status, body]; tests pass a fake.
  class S3
    class Error < StandardError; end

    attr_reader :bucket

    def initialize(endpoint:, bucket:, access_key_id:, secret_access_key:, region: nil, http: nil, now: -> { Time.now.utc })
      @endpoint = URI(endpoint)
      @bucket = bucket
      @access_key_id = access_key_id
      @secret_access_key = secret_access_key
      @region = region || @endpoint.host.split(".").first
      @http = http || method(:net_http)
      @now = now
    end

    # 200 if the bucket is there and these keys reach it, 404 if it is missing, anything else: not ours or not reachable.
    def bucket_status = request("HEAD").first

    # Whether the bucket already has exactly these CORS rules (the origins and the methods PUT, GET, HEAD): what put_cors would set, read back.
    def cors_matches?(origins)
      status, body = request("GET", query: { "cors" => "" })
      return false unless status == 200

      found = body.scan(%r{<AllowedOrigin>(.*?)</AllowedOrigin>}m).flatten.map(&:strip).sort
      methods = body.scan(%r{<AllowedMethod>(.*?)</AllowedMethod>}m).flatten.map(&:strip).sort
      found == origins.sort && methods.uniq == %w[GET HEAD PUT]
    end

    # Some S3 implementations want the location in the body, some refuse it: try without, then with. Returns the status of the last try.
    def create_bucket
      location = "<CreateBucketConfiguration><LocationConstraint>#{@region}</LocationConstraint></CreateBucketConfiguration>"
      status = nil
      [nil, location].each do |body|
        status = request("PUT", body: body).first
        return status if status.between?(200, 299)
      end
      status
    end

    # Replaces all CORS rules of the bucket: browsers may upload (PUT) and read (GET/HEAD) from `origins`. The S3 implementation is picky about the rule,
    # so we try from the fullest rule down to the one Hetzner documents. Returns [status, label of the variant that worked or nil].
    def put_cors(origins)
      allowed = origins.map { |origin| "<AllowedOrigin>#{origin}</AllowedOrigin>" }.join
      methods = "<AllowedMethod>PUT</AllowedMethod><AllowedMethod>GET</AllowedMethod><AllowedMethod>HEAD</AllowedMethod>"
      wrap = ->(inner) { "<CORSConfiguration><CORSRule>#{inner}</CORSRule></CORSConfiguration>" }
      variants = [
        ["with ETag and max age", wrap.call("#{allowed}#{methods}<AllowedHeader>*</AllowedHeader><ExposeHeader>ETag</ExposeHeader><MaxAgeSeconds>3600</MaxAgeSeconds>")],
        ["with max age", wrap.call("#{allowed}#{methods}<AllowedHeader>*</AllowedHeader><MaxAgeSeconds>3600</MaxAgeSeconds>")],
        ["as documented", wrap.call("<AllowedHeader>*</AllowedHeader>#{methods}#{allowed}")]
      ]
      status = nil
      variants.each do |label, xml|
        status = request("PUT", body: xml, query: { "cors" => "" }, md5: true).first
        return [status, label] if status.between?(200, 299)
      end
      [status, nil]
    end

    # The signed URL of a request for the bucket itself (key ""): the same as presign() of the core.
    def presign(method, query: {}, headers: {}, expires: 300)
      port = @endpoint.port == @endpoint.default_port ? "" : ":#{@endpoint.port}"
      host = "#{@bucket}.#{@endpoint.host}#{port}"
      stamp = @now.call.strftime("%Y%m%dT%H%M%SZ")
      day = stamp[0, 8]
      scope = "#{day}/#{@region}/s3/aws4_request"
      all_headers = { "host" => host }.merge(headers.transform_keys(&:downcase).transform_values(&:strip))
      names = all_headers.keys.sort
      signed_headers = names.join(";")
      params = query.merge(
        "X-Amz-Algorithm" => "AWS4-HMAC-SHA256",
        "X-Amz-Credential" => "#{@access_key_id}/#{scope}",
        "X-Amz-Date" => stamp,
        "X-Amz-Expires" => expires.to_s,
        "X-Amz-SignedHeaders" => signed_headers
      )
      canonical_query = params.sort_by { |name, _| name }.map { |name, value| "#{encode(name)}=#{encode(value)}" }.join("&")
      canonical_request = [method, "/", canonical_query, names.map { |name| "#{name}:#{all_headers[name]}\n" }.join, signed_headers, "UNSIGNED-PAYLOAD"].join("\n")
      to_sign = ["AWS4-HMAC-SHA256", stamp, scope, Digest::SHA256.hexdigest(canonical_request)].join("\n")
      key = hmac("AWS4#{@secret_access_key}", day)
      [@region, "s3", "aws4_request"].each { |part| key = hmac(key, part) }
      signature = OpenSSL::HMAC.hexdigest("SHA256", key, to_sign)
      "#{@endpoint.scheme}://#{host}/?#{canonical_query}&X-Amz-Signature=#{signature}"
    end

    private

    def request(method, body: nil, query: {}, md5: false)
      headers = {}
      if md5
        headers["content-type"] = "application/xml"
        headers["content-md5"] = [Digest::MD5.digest(body)].pack("m0")
      end
      @http.call(method, presign(method, query: query, headers: headers), headers, body)
    rescue SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError, Net::ProtocolError => e
      raise Error, "S3 #{method} #{@bucket}: #{e.message}"
    end

    # RFC 3986 as SigV4 wants it: everything except the unreserved characters is %-encoded.
    def encode(text) = URI.encode_www_form_component(text.to_s).gsub("+", "%20").gsub("%7E", "~")

    def hmac(key, data) = OpenSSL::HMAC.digest("SHA256", key, data)

    def net_http(method, url, headers, body)
      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 10
      http.read_timeout = 30
      req = Net::HTTP.const_get(method.capitalize).new(uri.request_uri, headers)
      req.body = body if body
      res = http.request(req)
      [res.code.to_i, res.body.to_s]
    end
  end
end
