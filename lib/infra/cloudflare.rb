# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "timeout"
require "uri"

module Infra
  # The part of the Cloudflare API that is needed: Pages projects and their custom domains. Account and token come from the environment
  # (CLOUDFLARE_ACCOUNT_ID, CLOUDFLARE_API_TOKEN); the token needs the permission Pages Write. `http` takes (method, url, headers, body) and returns
  # [status, body]; tests pass a fake.
  class Cloudflare
    class Error < StandardError; end

    BASE = "https://api.cloudflare.com/client/v4"

    def self.from_env(env = ENV)
      account = env["CLOUDFLARE_ACCOUNT_ID"].to_s
      token = env["CLOUDFLARE_API_TOKEN"].to_s
      account.empty? || token.empty? ? nil : new(account_id: account, token: token)
    end

    def initialize(account_id:, token:, http: nil)
      @account_id = account_id
      @token = token
      @http = http || method(:net_http)
    end

    # The Pages list takes at most 10 projects per page.
    PAGE_SIZE = 10

    def pages_projects
      names = []
      (1..100).each do |page|
        result = request("GET", "/pages/projects?page=#{page}&per_page=#{PAGE_SIZE}")
        fresh = result.map { |project| project["name"] } - names
        names.concat(fresh)
        break if fresh.empty? || result.size < PAGE_SIZE
      end
      names
    end

    def create_pages_project(name, production_branch = "main")
      request("POST", "/pages/projects", { name: name, production_branch: production_branch })
    end

    def pages_domains(project) = request("GET", "/pages/projects/#{project}/domains").map { |domain| domain["name"] }

    # name => { status:, message: } of the custom domains of a project. The status is `active` when the domain is validated and has its certificate;
    # until then (initializing, pending) the address does not answer over TLS. `message` is what Cloudflare says about the validation, if anything.
    def pages_domain_states(project)
      request("GET", "/pages/projects/#{project}/domains").to_h do |domain|
        message = [domain.dig("validation_data", "error_message"), domain.dig("verification_data", "error_message")].compact.reject(&:empty?).first
        [domain["name"], { status: domain["status"], message: message }]
      end
    end

    def add_pages_domain(project, domain) = request("POST", "/pages/projects/#{project}/domains", { name: domain })

    # Asks Cloudflare to validate a custom domain again (a first try that ran before the DNS record existed leaves the status `error`).
    def retry_pages_domain(project, domain) = request("PATCH", "/pages/projects/#{project}/domains/#{domain}")

    # Taking a custom domain off a project (a domain can belong to one project of the account only).
    def remove_pages_domain(project, domain) = request("DELETE", "/pages/projects/#{project}/domains/#{domain}")

    # The names of the Workers of the account, and taking one down (also when other Workers are bound to it).
    def worker_scripts = request("GET", "/workers/scripts").map { |script| script["id"] }

    def delete_worker(name) = request("DELETE", "/workers/scripts/#{name}?force=true")

    private

    def request(method, path, body = nil)
      headers = { "Authorization" => "Bearer #{@token}", "Content-Type" => "application/json" }
      status, text = @http.call(method, "#{BASE}/accounts/#{@account_id}#{path}", headers, body && JSON.generate(body))
      data = JSON.parse(text.to_s.empty? ? "{}" : text)
      return data["result"] || [] if status.between?(200, 299) && data["success"] != false

      messages = Array(data["errors"]).map { |e| "#{e['code']}: #{e['message']}" }.join("; ")
      raise Error, "#{method} #{path} failed (#{status}) #{messages}".strip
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
