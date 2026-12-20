# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "timeout"
require "uri"

module Infra
  # The sender domains of Brevo (the service that sends the sign-in mails): read one, add one, authenticate one. The key is BREVO_INFRA_API_KEY
  # (not the key of the id Worker, which may only send); it needs the resource Account. `http` takes (method, url, headers, body) and returns
  # [status, body]; tests pass a fake.
  class Brevo
    class Error < StandardError; end

    BASE = "https://api.brevo.com/v3"

    def self.from_env(env = ENV)
      key = env["BREVO_INFRA_API_KEY"].to_s
      key.empty? ? nil : new(api_key: key)
    end

    def initialize(api_key:, http: nil)
      @api_key = api_key
      @http = http || method(:net_http)
    end

    # What Brevo knows about the domain (a Hash with "authenticated", "verified", "dns_records"), or nil if it is not added there.
    def domain(name)
      request("GET", "/senders/domains/#{name}", allow_missing: true)
    end

    # Adds the domain; the answer holds the DNS records to publish.
    def create_domain(name)
      request("POST", "/senders/domains", { name: name })
    end

    # Asks Brevo to look at the DNS records and authenticate the domain; fails while the records are not seen.
    def authenticate(name)
      request("PUT", "/senders/domains/#{name}/authenticate")
    end

    # The mails sent through Brevo per day: { "YYYY-MM-DD" => { "requests" =>, "delivered" =>, "hardBounces" =>, … } }; days without mails are left out.
    def daily_mails(from, to)
      Array(request("GET", "/smtp/statistics/reports?startDate=#{from}&endDate=#{to}")["reports"]).to_h { |day| [day["date"], day] }
    end

    # The DNS records of an answer, whatever their keys are called: [{ host:, type:, value: }], with `host` as Brevo gives it ("@" is the domain itself).
    def self.records(data)
      (data["dns_records"] || {}).values.select { |r| r.is_a?(Hash) && r["host_name"] && r["type"] && r["value"] }
                                 .map { |r| { host: r["host_name"], type: r["type"], value: r["value"].to_s } }
    end

    private

    def request(method, path, body = nil, allow_missing: false)
      headers = { "api-key" => @api_key, "accept" => "application/json", "content-type" => "application/json" }
      status, text = @http.call(method, "#{BASE}#{path}", headers, body && JSON.generate(body))
      return nil if allow_missing && status == 404

      data = text.to_s.strip.empty? ? {} : JSON.parse(text)
      return data if status.between?(200, 299)

      raise Error, "#{method} #{path} failed (#{status}) #{data.is_a?(Hash) ? data['message'] : ''}".strip
    rescue JSON::ParserError
      raise Error, "#{method} #{path}: the answer is not JSON (#{status})"
    end

    def net_http(method, url, headers, body)
      uri = URI(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = 10
      http.read_timeout = 30
      req = Net::HTTP.const_get(method.capitalize).new(uri.request_uri, headers)
      req.body = body if body
      res = http.request(req)
      [res.code.to_i, res.body.to_s]
    rescue SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError => e
      raise Error, "#{method} #{uri.host}: #{e.class}: #{e.message}"
    end
  end
end
