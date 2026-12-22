# frozen_string_literal: true

require_relative "test_helper"

class S3Test < Minitest::Test
  # Answers with the statuses it is given, one per request; records every request.
  class FakeHttp
    attr_reader :calls

    def initialize(*statuses)
      @statuses = statuses
      @calls = []
    end

    def call(method, url, headers, body)
      @calls << [method, url, headers, body]
      [@statuses.shift || 200, ""]
    end
  end

  def s3(http)
    Infra::S3.new(endpoint: "https://nbg1.your-objectstorage.com", bucket: "b-test", access_key_id: "AKID", secret_access_key: "SECRET",
                  http: http, now: -> { Time.utc(2026, 12, 19, 20) })
  end

  # Same values as the presign() of editor/core/src/s3.ts gives for them (compared once by running both).
  def test_the_url_is_signed_like_the_core_does_it
    assert_equal "https://b-test.nbg1.your-objectstorage.com/?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKID%2F20261219%2Fnbg1%2Fs3%2Faws4_request" \
                 "&X-Amz-Date=20261219T200000Z&X-Amz-Expires=300&X-Amz-SignedHeaders=host" \
                 "&X-Amz-Signature=37f45979fab03d022c44843e736c83b987e5223c9b2241f7386dc2a9393fead2", s3(nil).presign("HEAD")
    url = s3(nil).presign("PUT", query: { "cors" => "" }, headers: { "content-type" => "application/xml", "content-md5" => "abc==" })
    assert_includes url, "X-Amz-SignedHeaders=content-md5%3Bcontent-type%3Bhost&cors=&X-Amz-Signature=995fe66cf55db7f786cb3b725b6ebc3dc8decf838aa54c599f019d94d05a5249"
  end

  def test_the_status_of_the_bucket_is_a_head_request
    http = FakeHttp.new(404)
    assert_equal 404, s3(http).bucket_status
    assert_equal "HEAD", http.calls.first[0]
  end

  def test_the_bucket_is_made_without_a_location_first_and_with_it_if_that_is_refused
    http = FakeHttp.new(400, 200)
    assert_equal 200, s3(http).create_bucket
    assert_nil http.calls[0][3]
    # at the endpoint and signed in a header: Hetzner takes it no other way
    assert_match(%r{\Ahttps://nbg1\.[^/?]+/[a-z0-9-]+\z}, http.calls[0][1])
    assert_match(/\AAWS4-HMAC-SHA256 Credential=.+, Signature=\h{64}\z/, http.calls[0][2]["authorization"])
    assert_includes http.calls[1][3], "<LocationConstraint>nbg1</LocationConstraint>"
  end

  def test_the_files_are_readable_for_everybody_once_published
    http = FakeHttp.new(200)
    assert_equal 200, s3(http).publish
    rule = JSON.parse(http.calls[0][3])["Statement"].first
    assert_equal [["s3:GetObject"], { "AWS" => ["*"] }], rule.values_at("Action", "Principal")
    assert_includes http.calls[0][1], "policy="
    refute s3(FakeHttp.new(404)).public?
  end

  def test_the_cors_rules_are_tried_from_the_fullest_to_the_documented_one
    http = FakeHttp.new(400, 400, 200)
    assert_equal [200, "as documented"], s3(http).put_cors(["https://a.example", "http://localhost:5174"])
    assert_equal 3, http.calls.size
    body = http.calls.last[3]
    assert_includes body, "<AllowedOrigin>https://a.example</AllowedOrigin><AllowedOrigin>http://localhost:5174</AllowedOrigin>"
    assert_equal [Digest::MD5.digest(body)].pack("m0"), http.calls.last[2]["content-md5"]
    assert_equal [400, nil], s3(FakeHttp.new(400, 400, 400)).put_cors(["https://a.example"])
  end

  # Answers one status and body for every request.
  class Reply
    def initialize(status, body) = (@status = status; @body = body)

    def call(*) = [@status, @body]
  end

  CORS_XML = "<CORSConfiguration><CORSRule><AllowedOrigin>https://b.example</AllowedOrigin><AllowedOrigin>https://a.example</AllowedOrigin>" \
             "<AllowedMethod>PUT</AllowedMethod><AllowedMethod>GET</AllowedMethod><AllowedMethod>HEAD</AllowedMethod></CORSRule></CORSConfiguration>"

  def test_the_cors_rules_are_compared_with_what_would_be_set
    assert s3(Reply.new(200, CORS_XML)).cors_matches?(["https://a.example", "https://b.example"])
    refute s3(Reply.new(200, CORS_XML)).cors_matches?(["https://a.example"])
    refute s3(Reply.new(200, CORS_XML.sub("<AllowedMethod>HEAD</AllowedMethod>", ""))).cors_matches?(["https://a.example", "https://b.example"])
    refute s3(Reply.new(404, "<Error><Code>NoSuchCORSConfiguration</Code></Error>")).cors_matches?(["https://a.example"])
  end

  def test_network_errors_become_one_error
    http = ->(*) { raise SocketError, "getaddrinfo failed" }
    error = assert_raises(Infra::S3::Error) { s3(http).bucket_status }
    assert_includes error.message, "getaddrinfo"
  end

  def test_a_refusal_by_a_proxy_becomes_one_error_too
    http = ->(*) { raise Net::HTTPServerException.new("403 refused", nil) }
    assert_raises(Infra::S3::Error) { s3(http).bucket_status }
  end  # Answers listing pages in turn and records the URLs.
  class Pages
    attr_reader :urls

    def initialize(*bodies) = (@bodies = bodies; @urls = [])

    def call(_method, url, _headers, _body)
      @urls << url
      [200, @bodies.shift, {}]
    end
  end

  def test_a_listing_follows_the_continuation_token
    first = "<ListBucketResult><IsTruncated>true</IsTruncated><NextContinuationToken>t/1=</NextContinuationToken>" \
            "<Contents><Key>files/a&amp;b</Key><Size>3</Size><LastModified>2026-12-01T00:00:00Z</LastModified><StorageClass>GLACIER</StorageClass></Contents></ListBucketResult>"
    second = "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>files/c</Key><Size>5</Size><LastModified>x</LastModified></Contents></ListBucketResult>"
    http = Pages.new(first, second)
    files = s3(http).list("files/")
    assert_equal [["files/a&b", 3, "GLACIER"], ["files/c", 5, "STANDARD"]], files.map { |f| [f[:key], f[:size], f[:storage_class]] }
    assert_includes http.urls[1], "continuation-token=t%2F1%3D"
    assert_includes http.urls[0], "prefix=files%2F"
  end

  def test_a_file_is_written_with_its_headers_signed_and_read_back
    http = FakeHttp.new(200)
    s3(http).put("files/a b/original.jpg", "jpeg", "Content-Type" => "image/jpeg", "x-amz-storage-class" => "GLACIER")
    method, url, headers, body = http.calls.first
    assert_equal ["PUT", "jpeg"], [method, body]
    assert url.start_with?("https://b-test.nbg1.your-objectstorage.com/files/a%20b/original.jpg?")
    assert_includes url, "X-Amz-SignedHeaders=content-type%3Bhost%3Bx-amz-storage-class"
    assert_equal({ "content-type" => "image/jpeg", "x-amz-storage-class" => "GLACIER" }, headers)
    assert_nil s3(FakeHttp.new(404)).get("files/none")
    assert_raises(Infra::S3::Error) { s3(FakeHttp.new(403)).get("files/cold") }
    assert_raises(Infra::S3::Error) { s3(FakeHttp.new(500)).put("files/x", "x") }
  end

  def test_a_cold_file_is_asked_back
    http = FakeHttp.new(202, 409)
    assert_equal 202, s3(http).restore("files/x", 3)
    assert_equal 409, s3(http).restore("files/x", 3)
    method, url, _, body = http.calls.first
    assert_equal ["POST", "<RestoreRequest><Days>3</Days></RestoreRequest>"], [method, body]
    assert_includes url, "/files/x?"
    assert_includes url, "&restore="
    assert_raises(Infra::S3::Error) { s3(FakeHttp.new(403)).restore("files/x", 3) }
  end
end
