# frozen_string_literal: true

require_relative "test_helper"

class CloudflareTest < Minitest::Test
  def test_from_env_needs_both_values
    assert_nil Infra::Cloudflare.from_env({ "CLOUDFLARE_ACCOUNT_ID" => "a" })
    assert_nil Infra::Cloudflare.from_env({ "CLOUDFLARE_API_TOKEN" => "t" })
    assert_kind_of Infra::Cloudflare, Infra::Cloudflare.from_env({ "CLOUDFLARE_ACCOUNT_ID" => "a", "CLOUDFLARE_API_TOKEN" => "t" })
  end

  def test_requests_carry_the_token_and_the_body_as_json
    seen = []
    http = lambda do |method, url, headers, body|
      seen << [method, url, headers["Authorization"], body]
      [200, JSON.generate(success: true, result: {})]
    end
    Infra::Cloudflare.new(account_id: "acc", token: "secret", http: http).add_pages_domain("proj", "a.example.org")
    assert_equal [["POST", "https://api.cloudflare.com/client/v4/accounts/acc/pages/projects/proj/domains", "Bearer secret", %({"name":"a.example.org"})]], seen
  end

  def test_pages_projects_are_read_page_by_page
    pages = { 1 => (1..10).map { |i| { "name" => "p#{i}" } }, 2 => [{ "name" => "last" }] }
    seen_urls = []
    http = lambda do |_method, url, _headers, _body|
      seen_urls << url
      [200, JSON.generate(success: true, result: pages.fetch(url[/[?&]page=(\d+)/, 1].to_i))]
    end
    names = Infra::Cloudflare.new(account_id: "a", token: "t", http: http).pages_projects
    assert_equal ["per_page=10"], seen_urls.map { |u| u[/per_page=\d+/] }.uniq
    assert_equal 11, names.size
    assert_equal "last", names.last
  end

  def test_an_error_names_the_status_and_the_messages_and_never_the_token
    http = ->(*) { [400, JSON.generate(success: false, errors: [{ code: 8_000_002, message: "Project already exists" }])] }
    error = assert_raises(Infra::Cloudflare::Error) { Infra::Cloudflare.new(account_id: "a", token: "secret", http: http).create_pages_project("x") }
    assert_match(/400.*8000002: Project already exists/, error.message)
    refute_includes error.message, "secret"
  end

  def test_an_answer_that_is_not_json_is_an_error
    error = assert_raises(Infra::Cloudflare::Error) { Infra::Cloudflare.new(account_id: "a", token: "t", http: ->(*) { [502, "<html>"] }).pages_projects }
    assert_match(/not JSON \(502\)/, error.message)
  end

  def test_analytics_asks_graphql_for_the_account
    seen = nil
    http = lambda do |method, url, headers, body|
      seen = [method, url, headers["Authorization"], JSON.parse(body)["query"]]
      [200, JSON.generate(data: { viewer: { accounts: [{ w: [1] }] } })]
    end
    assert_equal({ "w" => [1] }, Infra::Cloudflare.new(account_id: "acc", token: "t", http: http).analytics("w: x { y }"))
    assert_equal ["POST", "https://api.cloudflare.com/client/v4/graphql", "Bearer t"], seen.first(3)
    assert_includes seen[3], %(accounts(filter: {accountTag: "acc"}) { w: x { y } })
  end

  def test_analytics_errors_come_in_a_200
    http = ->(*) { [200, JSON.generate(data: nil, errors: [{ message: "not authorized for that account" }])] }
    error = assert_raises(Infra::Cloudflare::Error) { Infra::Cloudflare.new(account_id: "a", token: "t", http: http).analytics("w") }
    assert_match(/not authorized/, error.message)
  end

  def test_the_runs_of_the_cron_triggers_of_a_worker
    query = nil
    http = lambda do |_method, _url, _headers, body|
      query = JSON.parse(body)["query"]
      [200, JSON.generate(data: { viewer: { accounts: [{ s: [{ datetime: "2026-12-21T02:40:21Z", status: "success", cpuTimeUs: 1_377_334 }] }] } })]
    end
    runs = Infra::Cloudflare.new(account_id: "a", token: "t", http: http).scheduled_runs("w-dev", Time.utc(2026, 12, 14))
    assert_equal [{ at: Time.utc(2026, 12, 21, 2, 40, 21), status: "success", cpu_ms: 1377 }], runs
    assert_includes query, %(workersInvocationsScheduled(limit: 20, orderBy: [datetime_DESC], filter: {scriptName: "w-dev", datetime_geq: "2026-12-14T00:00:00Z"}))
  end

  def test_the_log_lines_of_a_worker_newest_first
    sent = nil
    http = lambda do |method, url, _headers, body|
      raise "wrong call" unless method == "POST" && url.end_with?("/accounts/a/workers/observability/telemetry/query")

      sent = JSON.parse(body)
      events = [{ timestamp: 1_000_000, "$metadata": { message: "old" } }, { timestamp: 2_000_000, "$metadata": { message: "new" } }]
      [200, JSON.generate(success: true, result: { events: { events: events } })]
    end
    lines = Infra::Cloudflare.new(account_id: "a", token: "t", http: http).log_lines("w-dev", "clean-up", Time.at(100), Time.at(200))
    assert_equal %w[new old], lines.map { |l| l[:message] }
    assert_equal Time.at(2000), lines.first[:at]
    assert_equal({ "from" => 100_000, "to" => 200_000 }, sent["timeframe"])
    assert_equal [{ "key" => "$metadata.service", "operation" => "eq", "type" => "string", "value" => "w-dev" },
                  { "key" => "$metadata.message", "operation" => "includes", "type" => "string", "value" => "clean-up" }], sent.dig("parameters", "filters")
  end

  def test_d1_query_gives_the_rows
    http = lambda do |method, url, _headers, body|
      raise "wrong call" unless method == "POST" && url.end_with?("/accounts/a/d1/database/db/query") && JSON.parse(body) == { "sql" => "SELECT 1" }

      [200, JSON.generate(success: true, result: [{ results: [{ n: 4 }] }])]
    end
    assert_equal [{ "n" => 4 }], Infra::Cloudflare.new(account_id: "a", token: "t", http: http).d1_query("db", "SELECT 1")
  end
end
