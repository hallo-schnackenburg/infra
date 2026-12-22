# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "openssl"
require "time"
require "uri"

module Infra
  # The part of an S3-compatible bucket (Hetzner Object Storage, Scaleway for the backup) that infra needs: does the bucket exist, make it, set its
  # CORS rules; list, read, write and remove files, and fetch one back from the cold storage class. Requests are signed like editor/core/src/s3.ts does
  # it (AWS Signature Version 4 in the query string, virtual-hosted style); no gem. `http` takes (method, url, headers, body) and returns
  # [status, body, headers] (headers with lower-case names); tests pass a fake.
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
        status = make(body)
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

    # Whether everybody may read the files (a new bucket is private): what publish would set, read back.
    def public?
      status, body = request("GET", query: { "policy" => "" })
      status == 200 && JSON.parse(body)["Statement"].any? { |rule| rule["Effect"] == "Allow" && rule["Principal"].to_s.include?("*") && Array(rule["Action"]).include?("s3:GetObject") }
    end

    # Lets everybody read the files, one by one: no list, no writing. Returns the status.
    def publish
      rule = { Sid: "PublicRead", Effect: "Allow", Principal: { AWS: ["*"] }, Action: ["s3:GetObject"], Resource: ["arn:aws:s3:::#{@bucket}/*"] }
      request("PUT", query: { "policy" => "" }, body: JSON.generate(Version: "2012-10-17", Statement: [rule])).first
    end

    # All files whose key starts with `prefix`: [{ key:, size:, modified:, storage_class: }], page by page (1000 keys a page).
    def list(prefix)
      files = []
      token = nil
      loop do
        query = { "list-type" => "2", "prefix" => prefix }
        query["continuation-token"] = token if token
        status, body = request("GET", query: query)
        raise Error, "listing #{@bucket}/#{prefix} failed (status #{status})" unless status == 200

        body.scan(%r{<Contents>(.*?)</Contents>}m).each do |(entry)|
          files << { key: unescape(tag(entry, "Key")), size: tag(entry, "Size").to_i, modified: tag(entry, "LastModified"), storage_class: tag(entry, "StorageClass") || "STANDARD" }
        end
        token = tag(body, "NextContinuationToken")
        break unless tag(body, "IsTruncated") == "true" && token
      end
      files
    end

    # A file: [body, headers], or nil when it is not there. A file in the cold storage class that has not been fetched back is refused (403).
    def get(key)
      status, body, headers = request("GET", key: key)
      return nil if status == 404
      raise Error, "reading #{@bucket}/#{key} failed (status #{status})" unless status == 200

      [body, headers || {}]
    end

    # Writes a file; `headers` such as content-type, cache-control and x-amz-storage-class are kept with it.
    def put(key, body, headers = {})
      status, = request("PUT", key: key, body: body, headers: headers)
      raise Error, "writing #{@bucket}/#{key} failed (status #{status})" unless status.between?(200, 299)
    end

    def delete(key)
      status, = request("DELETE", key: key)
      raise Error, "removing #{@bucket}/#{key} failed (status #{status})" unless status.between?(200, 299) || status == 404
    end

    # The headers of a file (x-amz-storage-class, x-amz-restore), or nil when it is not there.
    def head(key)
      status, _, headers = request("HEAD", key: key)
      return nil if status == 404
      raise Error, "looking at #{@bucket}/#{key} failed (status #{status})" unless status == 200

      headers || {}
    end

    # Asks for a file of the cold storage class to be readable for `days` days. 202: asked; 200: already readable; 409: already asked.
    def restore(key, days)
      body = "<RestoreRequest><Days>#{days}</Days></RestoreRequest>"
      status, = request("POST", key: key, body: body, query: { "restore" => "" }, md5: true)
      raise Error, "fetching back #{@bucket}/#{key} failed (status #{status})" unless [200, 202, 409].include?(status)

      status
    end

    # The signed URL of a request for a file (key "" is the bucket itself): the same as presign() of the core.
    def presign(method, key: "", query: {}, headers: {}, expires: 300)
      port = @endpoint.port == @endpoint.default_port ? "" : ":#{@endpoint.port}"
      host = "#{@bucket}.#{@endpoint.host}#{port}"
      path = "/#{key.split('/', -1).map { |part| encode(part) }.join('/')}"
      path = "/" if key.empty?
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
      canonical_request = [method, path, canonical_query, names.map { |name| "#{name}:#{all_headers[name]}\n" }.join, signed_headers, "UNSIGNED-PAYLOAD"].join("\n")
      to_sign = ["AWS4-HMAC-SHA256", stamp, scope, Digest::SHA256.hexdigest(canonical_request)].join("\n")
      key = hmac("AWS4#{@secret_access_key}", day)
      [@region, "s3", "aws4_request"].each { |part| key = hmac(key, part) }
      signature = OpenSSL::HMAC.hexdigest("SHA256", key, to_sign)
      "#{@endpoint.scheme}://#{host}#{path}?#{canonical_query}&X-Amz-Signature=#{signature}"
    end

    private

    def request(method, key: "", body: nil, query: {}, headers: {}, md5: false)
      headers = headers.transform_keys(&:downcase).compact
      if md5
        headers["content-type"] = "application/xml"
        headers["content-md5"] = [Digest::MD5.digest(body)].pack("m0")
      end
      # Net::HTTP sends a form content type when a body has none; the file would keep it.
      headers["content-type"] ||= "application/octet-stream" if body
      @http.call(method, presign(method, key: key, query: query, headers: headers), headers, body)
    rescue SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError, Net::ProtocolError => e
      raise Error, "S3 #{method} #{@bucket}/#{key}: #{e.message}"
    end

    # PUT of the bucket itself. Hetzner takes it only at the endpoint with the bucket in the path (the address of a bucket that is not there yet leads
    # nowhere) and only signed in a header (signed in the query string it answers "no such bucket").
    def make(body)
      stamp = @now.call.strftime("%Y%m%dT%H%M%SZ")
      scope = "#{stamp[0, 8]}/#{@region}/s3/aws4_request"
      hash = Digest::SHA256.hexdigest(body.to_s)
      headers = { "host" => @endpoint.host, "x-amz-content-sha256" => hash, "x-amz-date" => stamp }
      names = headers.keys.join(";")
      canonical = ["PUT", "/#{@bucket}", "", headers.map { |name, value| "#{name}:#{value}\n" }.join, names, hash].join("\n")
      to_sign = ["AWS4-HMAC-SHA256", stamp, scope, Digest::SHA256.hexdigest(canonical)].join("\n")
      key = [stamp[0, 8], @region, "s3", "aws4_request"].reduce("AWS4#{@secret_access_key}") { |secret, part| hmac(secret, part) }
      signature = OpenSSL::HMAC.hexdigest("SHA256", key, to_sign)
      headers["authorization"] = "AWS4-HMAC-SHA256 Credential=#{@access_key_id}/#{scope}, SignedHeaders=#{names}, Signature=#{signature}"
      headers["content-type"] = "application/xml" if body
      @http.call("PUT", "#{@endpoint.scheme}://#{@endpoint.host}/#{@bucket}", headers, body).first
    rescue SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError, Net::ProtocolError => e
      raise Error, "S3 PUT #{@bucket}: #{e.message}"
    end

    def tag(xml, name) = xml[%r{<#{name}>(.*?)</#{name}>}m, 1]

    def unescape(text) = text.to_s.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", '"').gsub("&apos;", "'").gsub("&amp;", "&")

    # RFC 3986 as SigV4 wants it: everything except the unreserved characters is %-encoded.
    def encode(text) = URI.encode_www_form_component(text.to_s).gsub("+", "%20").gsub("%7E", "~")

    def hmac(key, data) = OpenSSL::HMAC.digest("SHA256", key, data)

    def net_http(method, url, headers, body)
      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 10
      http.read_timeout = 120
      req = Net::HTTP.const_get(method.capitalize).new(uri.request_uri, headers)
      req.body = body if body
      res = http.request(req)
      [res.code.to_i, res.body.to_s, res.each_header.to_h]
    end
  end
end
