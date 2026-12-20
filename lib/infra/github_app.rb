# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "openssl"
require "timeout"
require "uri"

module Infra
  # What a GitHub App can be asked as itself, with a token it signs with its private key: where its webhook points, and pointing it elsewhere.
  # The callback address of the sign-in has no API: it is set once at GitHub. `http` takes (method, url, headers, body) and returns [status, body].
  class GitHubApp
    class Error < StandardError; end

    API = "https://api.github.com"

    # The private key may have its line breaks written as the two characters \n (as in the secrets files).
    # `client_id` is the issuer of the token (GitHub takes the client ID as well as the numeric id; the public address of an app is not usable, apps are private).
    def initialize(slug:, client_id:, private_key:, http: nil, clock: -> { Time.now.to_i })
      @slug = slug
      @client_id = client_id
      @private_key = private_key.gsub("\\n", "\n")
      @http = http || method(:net_http)
      @clock = clock
    end

    def hook_url = request("GET", "/app/hook/config", auth: true)["url"]

    def set_hook(url, secret)
      request("PATCH", "/app/hook/config", { url: url, content_type: "json", secret: secret, insecure_ssl: "0" }, auth: true)
    end

    # The token of the app itself: valid for ten minutes, made fresh for every call, never kept.
    def jwt
      now = @clock.call
      signing = [segment({ alg: "RS256", typ: "JWT" }), segment({ iat: now - 60, exp: now + 540, iss: @client_id })].join(".")
      "#{signing}.#{Base64.urlsafe_encode64(OpenSSL::PKey::RSA.new(@private_key).sign('SHA256', signing), padding: false)}"
    rescue OpenSSL::PKey::PKeyError => e
      raise Error, "the private key of #{@slug} cannot be read (#{e.message})"
    end

    private

    def segment(data) = Base64.urlsafe_encode64(JSON.generate(data), padding: false)

    def request(method, path, body = nil, auth: false)
      headers = { "Accept" => "application/vnd.github+json", "X-GitHub-Api-Version" => "2022-11-28", "User-Agent" => "schnackenburg-infra", "Content-Type" => "application/json" }
      headers["Authorization"] = "Bearer #{jwt}" if auth
      status, text = @http.call(method, "#{API}#{path}", headers, body && JSON.generate(body))
      data = JSON.parse(text.to_s.empty? ? "{}" : text)
      return data if status.between?(200, 299)

      raise Error, "#{method} #{path} failed (#{status}) #{data['message']}".strip
    rescue JSON::ParserError
      raise Error, "#{method} #{path}: the answer is not JSON (#{status})"
    end

    def net_http(method, url, headers, body)
      uri = URI(url)
      request = Net::HTTP.const_get(method.capitalize).new(uri, headers)
      request.body = body if body
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 30) { |http| http.request(request) }
      [response.code.to_i, response.body]
    rescue SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError => e
      raise Error, "#{method} #{uri.host}: #{e.class}: #{e.message}"
    end
  end
end
