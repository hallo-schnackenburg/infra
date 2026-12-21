# frozen_string_literal: true

require "json"
require "time"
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

    # A query of the GraphQL analytics API for this account: the data of `viewer.accounts[0]`.
    def analytics(fields)
      query = %({ viewer { accounts(filter: {accountTag: "#{@account_id}"}) { #{fields} } } })
      status, text = @http.call("POST", "#{BASE}/graphql", { "Authorization" => "Bearer #{@token}", "Content-Type" => "application/json" }, JSON.generate(query: query))
      data = JSON.parse(text.to_s.empty? ? "{}" : text)
      raise Error, "analytics failed (#{status}) #{Array(data["errors"]).map { |e| e["message"] }.join("; ")}".strip if status != 200 || data["errors"]

      data.dig("data", "viewer", "accounts", 0) || {}
    rescue JSON::ParserError
      raise Error, "analytics: the answer is not JSON (#{status})"
    end

# The runs of the cron triggers of a Worker since `since` (at most a week back: the analytics of this account reach no further), newest first.
def scheduled_runs(script, since)
  fields = %(s: workersInvocationsScheduled(limit: 20, orderBy: [datetime_DESC], filter: {scriptName: "#{script}", datetime_geq: "#{since.utc.iso8601}"}) { datetime status cpuTimeUs })
  Array(analytics(fields)["s"]).map { |run| { at: Time.parse(run["datetime"]), status: run["status"], cpu_ms: run["cpuTimeUs"].to_i / 1000 } }
end

# The log lines of a Worker that contain `text`, newest first (Workers Logs: kept three days on the Free plan, only for a Worker with [observability]).
def log_lines(script, text, since, now = Time.now)
  filters = [{ key: "$metadata.service", operation: "eq", type: "string", value: script }, { key: "$metadata.message", operation: "includes", type: "string", value: text }]
  result = request("POST", "/workers/observability/telemetry/query",
                   { queryId: "infra", view: "events", limit: 10, timeframe: { from: (since.to_f * 1000).to_i, to: (now.to_f * 1000).to_i }, parameters: { filters: filters } })
  Array(result.dig("events", "events")).map { |e| { at: Time.at(e["timestamp"].to_i / 1000.0), message: e.dig("$metadata", "message").to_s } }.sort_by { |l| -l[:at].to_f }
end

    # The rows of a read-only SQL statement on a D1 database.
    def d1_query(id, sql) = request("POST", "/d1/database/#{id}/query", { sql: sql }).dig(0, "results") || []

    # The names of the Workers of the account, and taking one down (also when other Workers are bound to it).
    def worker_scripts = request("GET", "/workers/scripts").map { |script| script["id"] }

    def delete_worker(name) = request("DELETE", "/workers/scripts/#{name}?force=true")

    # The id of a D1 database, or nil.
    def d1_id(name) = request("GET", "/d1/database?name=#{URI.encode_www_form_component(name)}").find { |db| db["name"] == name }&.fetch("uuid")

    # Size (file_size) and number of tables (num_tables) of a D1 database.
    def d1_info(id) = request("GET", "/d1/database/#{id}")

    # The tables of a D1 database that are its own (not those of Cloudflare).
    def d1_tables(id)
      answer = request("POST", "/d1/database/#{id}/query", { sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '_cf_%' AND name NOT LIKE 'sqlite_%'" })
      Array(answer).flat_map { |part| Array(part["results"]) }.map { |row| row["name"] }
    end

    # The whole D1 database as SQL (schema and rows): Cloudflare makes the dump while it is asked again and again with the bookmark of the first
    # answer, then names an address to fetch it from (valid for an hour). Gives up after `tries` answers.
    def export_d1(id, sleeper: ->(seconds) { sleep(seconds) }, tries: 60)
      path = "/d1/database/#{id}/export"
      answer = request("POST", path, { output_format: "polling" })
      bookmark = answer["at_bookmark"]
      tries.times do
        raise Error, "export of D1 #{id} failed: #{answer['error']}" if answer["status"] == "error"

        url = answer.dig("result", "signed_url")
        if answer["status"] == "complete" && url
          status, body = @http.call("GET", url, {}, nil)
          raise Error, "the export of D1 #{id} could not be fetched (#{status})" unless status == 200

          return body
        end
        sleeper.call(1)
        answer = request("POST", path, { output_format: "polling", current_bookmark: bookmark })
      end
      raise Error, "export of D1 #{id} did not finish"
    end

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
