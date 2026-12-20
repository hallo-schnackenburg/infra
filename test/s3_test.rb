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
    assert_includes http.calls[1][3], "<LocationConstraint>nbg1</LocationConstraint>"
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
  end
end
