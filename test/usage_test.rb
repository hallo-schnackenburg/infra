# frozen_string_literal: true

require_relative "test_helper"
require_relative "backup_test"

class UsageTest < Minitest::Test
  NOW = Time.utc(2026, 12, 20, 21, 0)
  DAY_MS = 86_400_000
  TODAY_MS = Time.utc(2026, 12, 20).to_i * 1000

  class FakeCloudflare
    attr_reader :queries

    def initialize(fail: false)
      @fail = fail
      @queries = []
    end

    def analytics(fields)
      raise Infra::Cloudflare::Error, "analytics failed (403) not allowed" if @fail

      if fields.start_with?("r:")
        raise "asked for #{fields}" unless fields.include?(%(requestHost_in: ["news.schnackenburg.de","schnackenburg-news-production.pages.dev"]))

        return { "r" => [{ "count" => 12, "sum" => { "visits" => 5 }, "dimensions" => { "requestHost" => "news.schnackenburg.de", "date" => "2026-12-20" } },
                         { "count" => 3, "sum" => { "visits" => 1 }, "dimensions" => { "requestHost" => "schnackenburg-news-production.pages.dev", "date" => "2026-12-19" } },
                         { "count" => 7, "sum" => { "visits" => 2 }, "dimensions" => { "requestHost" => "news.dev.schnackenburg.de", "date" => "2026-12-20" } }] }
      end
      if fields.start_with?("w:")
        { "w" => [{ "sum" => { "requests" => 100, "errors" => 2 }, "dimensions" => { "scriptName" => "schnackenburg-api-worker-dev", "date" => "2026-12-20" } },
                  { "sum" => { "requests" => 50, "errors" => 0 }, "dimensions" => { "scriptName" => "schnackenburg-api-worker-dev", "date" => "2026-12-19" } },
                  { "sum" => { "requests" => 85_000, "errors" => 0 }, "dimensions" => { "scriptName" => "schnackenburg-id-worker-production", "date" => "2026-12-01" } },
                  { "sum" => { "requests" => 7, "errors" => 0 }, "dimensions" => { "scriptName" => "schnackenburg-api-worker-dev", "date" => "2026-11-01" } }] }
      else
        { "d" => [{ "sum" => { "readQueries" => 9, "writeQueries" => 3 }, "dimensions" => { "databaseId" => "uuid-dev", "date" => "2026-12-18" } },
                  { "sum" => { "readQueries" => 1, "writeQueries" => 1 }, "dimensions" => { "databaseId" => "uuid-other", "date" => "2026-12-18" } }] }
      end
    end

    def d1_id(name) = { "schnackenburg-id-dev" => "uuid-dev", "schnackenburg-id-production" => "uuid-prod" }[name]

    def d1_query(id, sql)
      @queries << sql
      return [] unless id == "uuid-dev"
      return [{ "accounts" => 4, "active" => 1, "sessions" => 2 }] if sql.include?("COUNT")
      return [{ "at" => TODAY_MS + 5 }, { "at" => TODAY_MS - DAY_MS }] if sql.include?("FROM accounts")

      [{ "at" => TODAY_MS - (2 * DAY_MS) }]
    end
  end

  class FakeRunner
    Result = Infra::Runner::Result

    def initialize(fail: false) = @fail = fail

    def run(*command, chdir: nil, stdin: nil, env: nil)
      return Result.new(out: "", err: "HTTP 401: Bad credentials\n", ok: false) if @fail

      case command
      in ["gh", "api", "--paginate", /database-dev/, *] then Result.new(out: "2026-12-20T10:00:00Z\n2026-12-20T11:00:00Z\n2026-12-14T09:00:00Z\n", err: "", ok: true)
      in ["gh", "api", *] then Result.new(out: "", err: "", ok: true)
      in ["gh", "pr", "list", "-R", repo, *] then Result.new(out: repo.end_with?("dev") ? "4\n" : "0\n", err: "", ok: true)
      end
    end
  end

  class FakeBrevo
    def daily_mails(from, to)
      raise "range #{from}..#{to}" unless [from, to] == %w[2026-11-21 2026-12-20]

      { "2026-12-20" => { "requests" => 3, "delivered" => 2, "softBounces" => 1 }, "2026-12-01" => { "requests" => 1, "delivered" => 1 } }
    end
  end

  def setup
    @config = Infra::Config.load
    # Only news counts in these tests, whatever infra.yaml says.
    @config.analytics_apps.each { |app| @config.apps[app]["analytics"] = nil }
    @config.apps["news"]["analytics"] = "0123456789abcdef0123456789abcdef"
    files = { "files/aa/1/original.jpg" => "12345", "files/aa/1/preview-400.jpg" => "12", "files/bb/2/original.png" => "1" }
    source = BackupTest::FakeStore.new("schnackenburg-database-dev", files.transform_values { |body| { body: body, headers: {} } })
    def source.list(prefix) = super.map { |f| f.merge(modified: f[:key].include?("bb") ? "2026-12-10T08:00:00.000Z" : "2026-12-20T08:00:00.000Z") }
    @stores = ->(env) { env == "dev" ? { source: source } : nil }
  end

  def usage(cloudflare: FakeCloudflare.new, runner: FakeRunner.new, brevo: FakeBrevo.new)
    Infra::Usage.new(@config, runner: runner, cloudflare: cloudflare, brevo: brevo, stores: @stores, now: NOW)
  end

  def row(rows, label, env = nil) = rows.find { |r| r[:label] == label && r[:env] == env } || flunk("no row #{label} #{env}")

  def test_thirty_days_with_today_last
    assert_equal %w[2026-11-21 2026-12-20], usage.days.values_at(0, -1)
    assert_equal 30, usage.days.size
  end

  def test_page_views_and_visits_of_production_by_the_addresses_of_the_site
    rows = usage.visitors
    assert_equal [3, 12], row(rows, "news: Seitenaufrufe", "production")[:series].last(2), "the custom domain and the pages.dev address count, dev does not"
    assert_equal [1, 5], row(rows, "news: Besuche", "production")[:series].last(2)
    assert row(rows, "calendar: Seitenaufrufe", "production")[:missing], "no token in infra.yaml: not set up"
    assert(rows.none? { |r| r[:env] == "dev" })
  end

  def test_visitors_that_cannot_be_asked_show_the_error
    assert_equal [{ group: "Besucher", error: "analytics failed (403) not allowed" }], usage(cloudflare: FakeCloudflare.new(fail: true)).visitors
  end

  def test_requests_and_errors_per_worker_and_the_busiest_day_of_the_account
    rows = usage.workers
    api = row(rows, "api: Anfragen", "dev")[:series]
    assert_equal [50, 100], api.last(2)
    assert_equal 150, api.sum, "days before the thirty are left out"
    assert_equal 2, row(rows, "api: Fehler", "dev")[:series].last
    assert_equal 85_000, row(rows, "id: Anfragen", "production")[:series].sum
    total = row(rows, "Anfragen aller Worker")
    assert_equal [85_150, 100_000], [total[:series].sum, total[:limit]]
  end

  def test_d1_queries_of_the_database_of_the_environment
    rows = usage.d1
    assert_equal [9, 3], [row(rows, "Lesende Abfragen", "dev")[:series].sum, row(rows, "Schreibende Abfragen", "dev")[:series].sum]
    assert_equal 0, row(rows, "Lesende Abfragen", "production")[:series].sum
  end

  def test_accounts_and_sign_ins_are_counts_by_day
    cloudflare = FakeCloudflare.new
    rows = usage(cloudflare: cloudflare).people
    assert_equal [4, 1, 2], %w[Konten Aktiv\ in\ 7\ Tagen Offene\ Sitzungen].map { |l| row(rows, l, "dev")[:value] }
    assert_equal [0, 1, 1], row(rows, "Neue Konten", "dev")[:series].last(3)
    assert_equal [1, 0, 0], row(rows, "Anmeldungen", "dev")[:series].last(3)
    assert(cloudflare.queries.none? { |q| q.match?(/email|handle/i) }, "only counts and times are read")
    assert_includes cloudflare.queries.join, "last_seen_at >= #{TODAY_MS - (6 * DAY_MS)}"
  end

  def test_changes_and_open_suggestions_of_the_data
    rows = usage.data
    assert_equal [2, 3], [row(rows, "Änderungen", "dev")[:series].last, row(rows, "Änderungen", "dev")[:series].sum]
    assert_equal [4, 0], [row(rows, "Offene Vorschläge", "dev")[:value], row(rows, "Offene Vorschläge", "production")[:value]]
  end

  def test_photos_count_originals_and_all_bytes_by_day
    rows = usage.photos
    uploads = row(rows, "Hochgeladen", "dev")[:series]
    assert_equal [1, 2], [uploads.last, uploads.sum]
    assert_equal 7, row(rows, "Neuer Speicher", "dev")[:series].last
    assert_equal "keys missing", rows.find { |r| r[:env] == "production" }[:error]
  end

  def test_mails_add_up_what_did_not_arrive
    rows = usage.mails
    assert_equal [3, 4], [row(rows, "Versendet")[:series].last, row(rows, "Versendet")[:series].sum]
    assert_equal 1, row(rows, "Nicht zugestellt")[:series].last
    assert_equal "BREVO_INFRA_API_KEY missing", usage(brevo: nil).mails.first[:error]
  end

  def test_a_source_that_fails_gives_its_error_and_the_rest_stays
    rows = usage(cloudflare: FakeCloudflare.new(fail: true), runner: FakeRunner.new(fail: true)).collect[:rows]
    assert_equal ["analytics failed (403) not allowed"] * 3, rows.select { |r| %w[Besucher Worker D1].include?(r[:group]) }.map { |r| r[:error] }
    assert_equal "HTTP 401: Bad credentials", rows.find { |r| r[:group] == "Daten" }[:error]
    assert(rows.any? { |r| r[:label] == "Hochgeladen" && r[:series] })
  end

  def page
    data = { generated: NOW, envs: %w[dev production], map_pages: {}, map_workers: {}, usage: usage.collect }
    Infra::Dashboard.render(data)
  end

  def test_the_page_shows_dev_and_production_side_by_side_with_thirty_bars
    html = page[%r{<h2>Nutzung</h2>.*?</table>}m]
    api = html[%r{<tr><td>api: Anfragen</td>.*?</tr>}m]
    assert_equal 2, api.scan('<svg class="spark"').size
    assert_equal 30, api[%r{<svg.*?</svg>}m].scan("<rect").size
    assert_includes api, "<title>20.12.: 100</title>"
    assert_match %r{<td class="num"><span class="s bad">2</span></td>}, html[%r{<tr><td>api: Fehler</td>.*?</tr>}m]
    assert_match %r{<span class="s warn">100</span>}, html[%r{<tr><td>Anfragen aller Worker.*?</tr>}m], "the busiest day is above 80 % of the limit"
    assert_includes html, "Anfragen aller Worker (Grenze 100.000 am Tag)"
    assert_includes html, "<td class=\"num\">85.150</td>"
    assert_includes html[%r{<tr><td>calendar: Seitenaufrufe</td>.*?</tr>}m], %(<td colspan="4" class="muted gap">nicht eingerichtet</td>)
    assert_includes html[%r{<tr><td>news: Seitenaufrufe</td>.*?</tr>}m], "<title>20.12.: 12</title>"
  end

  def test_the_page_without_usage_has_no_section
    data = { generated: NOW, envs: %w[dev], map_pages: {}, map_workers: {}, usage: { skipped: true } }
    refute_includes Infra::Dashboard.render(data), "Nutzung"
  end
end
