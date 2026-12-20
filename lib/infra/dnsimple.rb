# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "timeout"
require "uri"

module Infra
  # DNS records at DNSimple (the zone stays there): reading and creating CNAME records. Account and token from DNSIMPLE_ACCOUNT_ID and
  # DNSIMPLE_API_TOKEN. `http` takes (method, url, headers, body) and returns [status, body]; tests pass a fake.
  class DNSimple
    class Error < StandardError; end

    BASE = "https://api.dnsimple.com/v2"

    def self.from_env(zone, env = ENV)
      account = env["DNSIMPLE_ACCOUNT_ID"].to_s
      token = env["DNSIMPLE_API_TOKEN"].to_s
      account.empty? || token.empty? ? nil : new(account_id: account, token: token, zone: zone)
    end

    def initialize(account_id:, token:, zone:, http: nil)
      @account_id = account_id
      @token = token
      @zone = zone
      @http = http || method(:net_http)
    end

    # The contents of the records of a type on a name ("kalender.dev"; "" is the apex), as DNSimple has them.
    def contents(name, type)
      records = request("GET", "/records?name=#{URI.encode_www_form_component(name)}&type=#{type}")
      records.select { |r| r["name"] == name && r["type"] == type }.map { |r| r["content"].to_s }
    end

    # The content of the CNAME record `name`, or nil if there is none. Without a trailing dot.
    def cname(name) = cname_record(name)&.fetch(:content)

    # { id:, content: } of the CNAME record `name`, or nil if there is none.
    def cname_record(name)
      records = request("GET", "/records?name=#{URI.encode_www_form_component(name)}&type=CNAME")
      found = records.find { |r| r["name"] == name && r["type"] == "CNAME" } or return nil
      { id: found["id"], content: found["content"].to_s.chomp(".") }
    end

    # Points an existing CNAME record to another target.
    def update_cname(id, content) = request("PATCH", "/records/#{id}", { content: content })

    # The records of another type on the same name (a CNAME cannot exist next to them): [{ id:, type:, content: }].
    def others(name)
      records = request("GET", "/records?name=#{URI.encode_www_form_component(name)}")
      records.select { |r| r["name"] == name && r["type"] != "CNAME" }.map { |r| { id: r["id"], type: r["type"], content: r["content"].to_s } }
    end

    def create_cname(name, content, ttl: 3600) = create_record(name, "CNAME", content, ttl: ttl)

    def create_record(name, type, content, ttl: 3600)
      request("POST", "/records", { name: name, type: type, content: content, ttl: ttl })
    end

    private

    def request(method, path, body = nil)
      headers = { "Authorization" => "Bearer #{@token}", "Accept" => "application/json", "Content-Type" => "application/json" }
      status, text = @http.call(method, "#{BASE}/#{@account_id}/zones/#{@zone}#{path}", headers, body && JSON.generate(body))
      data = JSON.parse(text.to_s.empty? ? "{}" : text)
      return data["data"] || [] if status.between?(200, 299)

      raise Error, ["#{method} #{path} failed (#{status}) #{data['message']}".strip, body && "sent #{JSON.generate(body)}", reasons(data["errors"])].compact.join("; ")
    rescue JSON::ParserError
      raise Error, "#{method} #{path}: the answer is not JSON (#{status})"
    end

    # What DNSimple says is wrong, field by field (`errors` is a hash of field => list of reasons).
    def reasons(errors)
      return nil if errors.nil? || errors.empty?
      return errors.to_s unless errors.is_a?(Hash)

      errors.map { |field, list| "#{field}: #{Array(list).join(', ')}" }.join("; ")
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
