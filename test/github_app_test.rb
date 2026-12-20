# frozen_string_literal: true

require_relative "test_helper"

class GitHubAppTest < Minitest::Test
  KEY = OpenSSL::PKey::RSA.new(2048)

  class Http
    attr_reader :calls

    def initialize(hook_url: "https://old.example/hook", fail_with: nil)
      @hook_url = hook_url
      @fail_with = fail_with
      @calls = []
    end

    def call(method, url, headers, body)
      @calls << [method, url, headers, body]
      return [@fail_with, JSON.generate(message: "Bad credentials")] if @fail_with

      case [method, url]
      in ["GET", %r{/app/hook/config\z}] then [200, JSON.generate(url: @hook_url, content_type: "json")]
      in ["PATCH", %r{/app/hook/config\z}] then [200, JSON.generate(JSON.parse(body))]
      end
    end
  end

  def app(http, key: KEY.to_pem) = Infra::GitHubApp.new(slug: "my-app", client_id: "Iv23abc", private_key: key, http: http, clock: -> { 1_000_000 })

  def test_the_hook_url_is_asked_with_a_token_the_app_signed_itself
    http = Http.new
    assert_equal "https://old.example/hook", app(http).hook_url
    token = http.calls.last[2]["Authorization"].delete_prefix("Bearer ")
    header, payload, signature = token.split(".")
    assert_equal({ "alg" => "RS256", "typ" => "JWT" }, JSON.parse(Base64.urlsafe_decode64(header)))
    assert_equal({ "iat" => 999_940, "exp" => 1_000_540, "iss" => "Iv23abc" }, JSON.parse(Base64.urlsafe_decode64(payload)))
    assert KEY.public_key.verify("SHA256", Base64.urlsafe_decode64(signature), "#{header}.#{payload}")
  end

  def test_no_public_call_is_made_the_client_id_is_the_issuer
    http = Http.new
    app(http).hook_url
    assert_equal ["GET /app/hook/config"], http.calls.map { |c| "#{c[0]} #{URI(c[1]).path}" }
  end

  def test_the_hook_is_set_with_url_secret_and_json
    http = Http.new
    app(http).set_hook("https://new.example/hook", "s3cret")
    method, url, _, body = http.calls.last
    assert_equal "PATCH", method
    assert_equal "https://api.github.com/app/hook/config", url
    assert_equal({ "url" => "https://new.example/hook", "content_type" => "json", "secret" => "s3cret", "insecure_ssl" => "0" }, JSON.parse(body))
  end

  def test_a_key_with_line_breaks_written_as_backslash_n_works
    assert_equal "https://old.example/hook", app(Http.new, key: KEY.to_pem.gsub("\n", "\\n")).hook_url
  end

  def test_errors_name_the_call_and_the_message
    error = assert_raises(Infra::GitHubApp::Error) { app(Http.new(fail_with: 401)).hook_url }
    assert_includes error.message, "GET /app/hook/config failed (401) Bad credentials"
  end

  def test_an_unreadable_key_is_named
    error = assert_raises(Infra::GitHubApp::Error) { app(Http.new, key: "not a key").hook_url }
    assert_includes error.message, "private key of my-app cannot be read"
  end
end
