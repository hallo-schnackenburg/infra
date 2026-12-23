# frozen_string_literal: true

require "socket"
require_relative "test_helper"
require_relative "backup_test"

class DashboardTest < Minitest::Test
  NOW = Time.utc(2026, 12, 20, 21, 0)

  class FakeRunner
    Result = Infra::Runner::Result
    attr_reader :calls

    def initialize(fail_repo: nil)
      @fail_repo = fail_repo
      @calls = []
    end

    def run(*command, chdir: nil, stdin: nil, env: nil)
      @calls << command
      case command
      in ["gh", "run", "list", "-R", repo, *]
        return Result.new(out: "", err: "HTTP 404: Not Found\nmore", ok: false) if repo == @fail_repo

        runs = [
          { "workflowName" => "build", "conclusion" => "success", "status" => "completed", "createdAt" => "2026-12-20T20:00:00Z", "event" => "schedule", "headBranch" => "main", "url" => "u1" },
          { "workflowName" => "build", "conclusion" => "failure", "status" => "completed", "createdAt" => "2026-12-20T20:30:00Z", "event" => "push", "headBranch" => "main", "url" => "u2" },
          { "workflowName" => "validate", "conclusion" => "failure", "status" => "completed", "createdAt" => "2026-12-20T20:40:00Z", "event" => "push", "headBranch" => "submission/x", "url" => "u3" }
        ]
        Result.new(out: JSON.generate(runs), err: "", ok: true)
      in ["gh", "api", %r{compare/main\.\.\.staging}, *] then Result.new(out: "3\n", err: "", ok: true)
      in ["gh", "api", %r{/commits/artifacts}, *] then Result.new(out: "2026-12-19T10:00:00Z\n", err: "", ok: true)
      end
    end
  end

  class FakeCloudflare
    def d1_id(name) = name.end_with?("-dev") ? "uuid" : nil

    def d1_info(_id) = { "file_size" => 98_304, "num_tables" => 7 }

    def worker_scripts = %w[schnackenburg-api-worker-dev schnackenburg-api-worker-pr-12 schnackenburg-id-worker-local-sven]

    # dev: last night, with its log line; production: a failed run two days ago, its log gone.
    def scheduled_runs(script, _since)
      return [{ at: Time.utc(2026, 12, 20, 2, 40), status: "success", cpu_ms: 1377 }, { at: Time.utc(2026, 12, 19, 2, 40), status: "success", cpu_ms: 900 }] if script.end_with?("-dev")

      [{ at: Time.utc(2026, 12, 18, 2, 40), status: "exceededCpu", cpu_ms: 51 }]
    end

    def log_lines(script, text, _since, _now)
      raise "asked for #{text}" unless text == "clean-up of the store"
      return [] unless script.end_with?("-dev")

      [{ at: Time.utc(2026, 12, 20, 2, 40, 5), message: "clean-up of the store: 3 of 120 pictures deleted, 2 left for the next time" },
       { at: Time.utc(2026, 12, 19, 2, 40, 3), message: "clean-up of the store: 9 of 125 pictures deleted, 0 left for the next time" }]
    end
  end

  def setup
    @config = Infra::Config.load
    source = BackupTest::FakeStore.new("schnackenburg-database-dev", "files/a" => { body: "12345", headers: {} }, "files/b" => { body: "123", headers: {} })
    target = BackupTest::FakeStore.new("schnackenburg-backup-dev", "files/a" => { body: "12345", headers: {} }, "accounts/2026-12-19.sql" => { body: "x", headers: {} },
                                                                   "accounts/2026-12-20.sql" => { body: "x", headers: {} }, "state/gone.json" => { body: '{"files/z":"2026-12-19"}', headers: {} })
    @stores = ->(env) { env == "dev" ? { source: source, target: target } : nil }
  end

  def dashboard(runner: FakeRunner.new, plan: nil, http: ->(urls) { urls.map { |url| { status: url.include?("kalender") ? 502 : 200, ms: url.end_with?("/api/health") ? 7 : 40 } } })
    Infra::Dashboard.new(@config, "/root", runner: runner, cloudflare: FakeCloudflare.new, stores: @stores, plan: plan, http: http, now: NOW)
  end

  def test_the_addresses_are_asked_with_their_health
    sites = dashboard.sites
    calendar = sites.find { |s| s[:app] == "calendar" && s[:env] == "production" }
    assert_equal ["https://kalender.schnackenburg.de", 502, 502], [calendar[:url], calendar[:status], calendar[:health]]
    assert_nil sites.find { |s| s[:app] == "id" }[:health]
    assert_equal ["https://neu.schnackenburg.de", nil], sites.find { |s| s[:app] == "website" && s[:env] == "production" }.values_at(:url, :health), "website has no /api"
  end

  def test_the_site_an_app_replaces_is_shown_for_comparison_in_the_column_of_production_and_does_not_colour_the_app
    http = ->(urls) { urls.map { |url| { status: url == "https://schnackenburg.de/" ? 503 : 200, ms: url == "https://schnackenburg.de/" ? 2361 : 40 } } }
    sites = dashboard(http: http).sites
    assert_equal [{ app: "website (wp)", env: "production", url: "https://schnackenburg.de/", status: 503, ms: 2361, health: nil, replaced_by: "website" }],
                 sites.select { |s| s[:replaced_by] }
    html = Infra::Dashboard.render(dashboard(http: http).collect)
    assert_match %r{<tr><td>website \(wp\)</td><td>–</td><td>–</td><td><a href="https://schnackenburg.de/"><span class="s bad">503</span></a> <span class="muted">2.361 ms</span></td></tr>}, html
    assert_match %r{<g class="node ok" [^>]*><rect[^>]*/><text[^>]*>website</text>}, html, "the old site does not make website look broken"
  end

  def test_the_time_shown_is_the_download_of_the_page_on_the_open_connection
    html = Infra::Dashboard.render(dashboard.collect)
    assert_includes html, %(<span class="muted">40 ms</span>)
    refute_includes html, ">7 ms<", "the time of /api/health is not shown"
  end

  # A server on this machine that counts connections and requests; `pause` seconds pass between the head of an answer and its body.
  def with_server(pause: 0)
    server = TCPServer.new("127.0.0.1", 0)
    seen = { connections: 0, paths: [] }
    thread = Thread.new do
      loop do
        client = server.accept
        seen[:connections] += 1
        Thread.new(client) do |c|
          while (line = c.gets)
            seen[:paths] << line.split[1]
            nil while (header = c.gets) && header != "\r\n"
            c.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\n")
            sleep pause
            c.write("ok")
          end
          c.close
        end
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}", seen
  ensure
    thread&.kill
    server&.close
  end

  # The probe opens one connection per host, asks the first address once to open it, then every address again; the time shown is that of
  # the second request.
  def test_the_probe_asks_over_one_connection_and_times_the_request_on_the_open_one
    with_server do |base, seen|
      ticks = [1.0, 1.04, 2.0, 2.01].each
      result = dashboard(http: nil).send(:net_probe, ["#{base}/", "#{base}/api/health"], clock: -> { ticks.next })
      assert_equal [{ status: 200, ms: 40 }, { status: 200, ms: 10 }], result
      assert_equal [1, ["/", "/", "/api/health"]], seen.values
    end
  end

  def test_the_time_lasts_until_the_whole_answer_is_downloaded_not_only_its_head
    with_server(pause: 0.3) do |base, _|
      ms = dashboard(http: nil).send(:net_probe, ["#{base}/"]).first[:ms]
      assert_operator ms, :>=, 300
    end
  end

  def test_an_address_that_does_not_answer_is_named_by_its_error
    site = dashboard(http: ->(_) { raise SocketError, "no" }).sites.first
    assert_equal "SocketError", site[:status]
  end

  def test_the_newest_run_per_workflow_on_main_and_dev_and_the_newest_scheduled_one
    runs = dashboard.runs
    build = runs.find { |r| r[:repo] == "hallo-schnackenburg/news" && r[:workflow] == "build" }
    assert_equal ["failure", Time.utc(2026, 12, 20, 20, 30), Time.utc(2026, 12, 20, 20)], [build[:conclusion], build[:at], build[:scheduled]]
    refute(runs.any? { |r| r[:workflow] == "validate" }, "runs of other branches are left out")
    assert_includes runs.map { |r| r[:repo] }, "hallo-schnackenburg/infra"
    assert_includes runs.map { |r| r[:repo] }, "hallo-schnackenburg/database-production"
  end

  def test_a_repository_that_cannot_be_asked_gives_an_error_row_and_the_rest_stays
    runs = dashboard(runner: FakeRunner.new(fail_repo: "hallo-schnackenburg/news")).runs
    assert_equal [{ repo: "hallo-schnackenburg/news", error: "HTTP 404: Not Found" }], runs.select { |r| r[:error] }
    assert(runs.any? { |r| r[:repo] == "hallo-schnackenburg/photos" })
  end

  def test_storage_d1_releases_and_short_lived_environments
    data = dashboard.collect
    dev = data[:storage].find { |r| r[:env] == "dev" }
    assert_equal({ env: "dev", bucket: "schnackenburg-database-dev", files: 2, bytes: 8, backup: "schnackenburg-backup-dev", backup_files: 1, backup_bytes: 31,
                   accounts: "accounts/2026-12-20.sql", data: nil, gone: 1 }, dev)
    assert_equal "keys missing", data[:storage].find { |r| r[:env] == "production" }[:error]
    assert_equal [{ env: "dev", name: "schnackenburg-id-dev", bytes: 98_304, tables: 7 }, { env: "staging", name: "schnackenburg-id-staging", error: "missing" },
                  { env: "production", name: "schnackenburg-id-production", error: "missing" }], data[:d1]
    assert_equal [{ app: "id", repo: "hallo-schnackenburg/id", ahead: 3 }, { app: "editor", repo: "hallo-schnackenburg/editor", ahead: 3 }], data[:releases]
    assert_equal %w[schnackenburg-api-worker-pr-12 schnackenburg-id-worker-local-sven], data[:ephemeral].map { |r| r[:name] }
    assert_equal Time.utc(2026, 12, 19, 10), data[:data].first[:built]
    assert_equal({ "id" => "schnackenburg-id-worker", "editor" => "schnackenburg-editor-worker", "api" => "schnackenburg-api-worker" }, data[:map_workers])
    assert_equal "fotos.schnackenburg.de", data[:map_pages]["photos"]
  end

def test_the_last_clean_up_of_the_store_with_what_it_deleted_and_a_failed_one_as_failed
  sweep = dashboard.collect[:sweep]
  assert_equal({ env: "dev", script: "schnackenburg-api-worker-dev", at: Time.utc(2026, 12, 20, 2, 40), status: "success", cpu_ms: 1377, deleted: 3, total: 120, left: 2 }, sweep[0])
  assert_equal({ env: "production", script: "schnackenburg-api-worker-production", at: Time.utc(2026, 12, 18, 2, 40), status: "exceededCpu", cpu_ms: 51, deleted: nil, total: nil, left: nil }, sweep.last)
  html = page
  assert_includes html, "<h2>Aufräumen</h2>"
  assert_includes html, "3 von 120"
  assert_includes html, "1.377 ms"
  assert_match %r{<span class="s ok">vor 18 h</span>}, html
  assert_match %r{<span class="s warn">2</span>}, html
  assert_match %r{<span class="s bad">vor 3 Tagen: exceededCpu</span>}, html
end

  def test_what_apply_would_do_is_listed_without_what_is_ok
    item = ->(status, title) { Infra::Plan::Item.new(kind: "backup", status: status, title: title, detail: "d") }
    open = dashboard(plan: ->(_) { [item.call(:ok, "a"), item.call(:manual, "b")] }).open_items("dev")
    assert_equal({ env: "dev", ok: 1, items: [{ status: :manual, kind: "backup", title: "b", detail: "d" }] }, open)
    assert dashboard.open_items("dev")[:skipped]
  end

  def page
    data = dashboard(plan: ->(_) { [Infra::Plan::Item.new(kind: "dns", status: :manual, title: "CNAME <x>", detail: "by hand")] }).collect
    Infra::Dashboard.render(data, tokens: ":root { --surface: #fff; }")
  end

  def test_a_release_shows_only_what_dev_has_and_main_not_yet
    html = page
    assert_includes html, "3 Commits"
    refute_includes html, "main vor dev" # only the merge commits of the releases: never anything to do
  end

  def test_the_page_shows_failures_as_failures
    html = page
    assert_includes html, ":root { --surface: #fff; }"
    assert_match %r{<span class="s bad">failure</span>}, html
    assert_match %r{<span class="s bad">502</span>}, html
    assert_match %r{<span class="s warn">3 Commits</span>}, html
    assert_match %r{<span class="s bad">missing</span>}, html
    assert_includes html, "CNAME &lt;x&gt;"
    assert_includes html, "schnackenburg-api-worker-pr-12"
    assert_includes html, "vor 35 h"
  end

  def test_the_map_marks_what_fails
    svg = page[%r{<svg.*</svg>}m]
    state = ->(label) { svg[%r{<g class="node ([a-z]*)"[^>]*><rect[^>]*/><text x="12" y="19">#{label}</text>}, 1] }
    assert_equal "bad", state.call("calendar")
    assert_equal "ok", state.call("photos")
    assert_equal "bad", state.call("D1")
    assert_equal "", state.call("Brevo")
    assert_equal 7 + 5 + 2 + 9 + 1, svg.scan("<path").size, "visitors to 7 pages, 5 pages to their Worker, 2 between Workers, 9 to data and backup, 1 build"
  end

  def test_sizes_and_ages_read_german
    html = page
    assert_includes html, "98,3 kB"
    refute_includes html, "98.3 kB"
  end
end
