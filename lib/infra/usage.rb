# frozen_string_literal: true

require "date"
require "json"

module Infra
  # The usage figures of the dashboard: for every metric a series of the last DAYS days (UTC, today last), or a single figure. Each source is
  # asked on its own (one that fails gives a row with :error, the rest stays). Only counts leave the services: no addresses, no names.
  class Usage
    DAYS = 30
    # The Workers Free plan allows this many requests per day, for all Workers of the account together (developers.cloudflare.com/workers/platform/limits).
    WORKER_REQUESTS_PER_DAY = 100_000

    def initialize(config, runner:, cloudflare:, brevo: nil, stores: nil, now: Time.now)
      @config = config
      @runner = runner
      @cloudflare = cloudflare
      @brevo = brevo
      @stores = stores
      @today = now.utc.to_date
    end

    def days = (0...DAYS).map { |n| (@today - DAYS + 1 + n).to_s }

    def envs = @config.watched_env_names

    # { days:, rows: [{ group:, label:, env:, series: [..] | value:, … }] }, in the order of the page.
    def collect
      parts = [-> { visitors }, -> { workers }, -> { d1 }, -> { people }, -> { data }, -> { photos }, -> { mails }]
      rows = parts.map { |part| Thread.new { part.call rescue [{ group: "?", error: $!.message }] } }.flat_map(&:value)
      { days: days, rows: rows }
    end

    # Page views and visits of the sites that count them (Cloudflare Web Analytics, infra.yaml `analytics`, production only), by the addresses
    # the pages are served at.
    def visitors
      env = envs.last
      apps = @config.analytics_apps
      return [] if apps.empty?

      hosts = apps.to_h { |app| [app, @config.analytics_hosts(app, env)] }
      counted = apps.select { |app| @config.analytics_token(app) }
      rows = counted.empty? ? [] : Array(@cloudflare.analytics(%(r: rumPageloadEventsAdaptiveGroups(limit: 5000, filter: {date_geq: "#{days.first}", date_leq: "#{days.last}", requestHost_in: #{JSON.generate(counted.flat_map { |app| hosts[app] })}}) { count sum { visits } dimensions { requestHost date } }))["r"])
      apps.flat_map do |app|
        next [{ group: "Besucher", label: "#{app}: Seitenaufrufe", env: env, missing: true }] unless counted.include?(app)

        mine = rows.select { |r| hosts[app].include?(r.dig("dimensions", "requestHost")) }
        [{ group: "Besucher", label: "#{app}: Seitenaufrufe", env: env, series: days.map { |d| mine.select { |r| r.dig("dimensions", "date") == d }.sum { |r| r["count"].to_i } } },
         { group: "Besucher", label: "#{app}: Besuche", env: env, series: series(mine, "visits") }]
      end
    rescue Cloudflare::Error => e
      [{ group: "Besucher", error: e.message }]
    end

    # Requests and errors of every Worker, and the busiest day of the account against the limit of the Free plan.
    def workers
      answer = @cloudflare.analytics(%(w: workersInvocationsAdaptive(limit: 2000, filter: {date_geq: "#{days.first}", date_leq: "#{days.last}"}) { sum { requests errors } dimensions { scriptName date } }))
      rows = Array(answer["w"])
      per = ->(name, field) { series(rows.select { |r| r.dig("dimensions", "scriptName") == name }, field) }
      result = @config.app_names.select { |app| @config.apps.fetch(app)["worker"] }.flat_map do |app|
        envs.flat_map do |env|
          name = @config.name(app, :worker, env)
          [{ group: "Worker", label: "#{app}: Anfragen", env: env, series: per.call(name, "requests") },
           { group: "Worker", label: "#{app}: Fehler", env: env, series: per.call(name, "errors"), bad_above: 0 }]
        end
      end
      total = series(rows, "requests")
      result << { group: "Worker", label: "Anfragen aller Worker", series: total, limit: WORKER_REQUESTS_PER_DAY }
    rescue Cloudflare::Error => e
      [{ group: "Worker", error: e.message }]
    end

    # Read and write queries of the D1 database of id.
    def d1
      answer = @cloudflare.analytics(%(d: d1AnalyticsAdaptiveGroups(limit: 2000, filter: {date_geq: "#{days.first}", date_leq: "#{days.last}"}) { sum { readQueries writeQueries } dimensions { databaseId date } }))
      rows = Array(answer["d"])
      envs.flat_map do |env|
        id = @cloudflare.d1_id(@config.name("id", :d1, env))
        mine = rows.select { |r| r.dig("dimensions", "databaseId") == id }
        [{ group: "D1", label: "Lesende Abfragen", env: env, series: series(mine, "readQueries") },
         { group: "D1", label: "Schreibende Abfragen", env: env, series: series(mine, "writeQueries") }]
      end
    rescue Cloudflare::Error => e
      [{ group: "D1", error: e.message }]
    end

    # Accounts and sign-ins, counted in the D1 database of id (times there are milliseconds).
    def people
      since = ms(@today - DAYS + 1)
      envs.flat_map do |env|
        id = @cloudflare.d1_id(@config.name("id", :d1, env)) or next [{ group: "Anwender", env: env, error: "D1 missing" }]

        counts = @cloudflare.d1_query(id, <<~SQL).first || {}
          SELECT (SELECT COUNT(*) FROM accounts) AS accounts,
                 (SELECT COUNT(*) FROM accounts WHERE last_seen_at >= #{ms(@today - 6)}) AS active,
                 (SELECT COUNT(*) FROM sessions WHERE expires_at > #{ms(@today + 1)}) AS sessions
        SQL
        fresh = @cloudflare.d1_query(id, "SELECT created_at AS at FROM accounts WHERE created_at >= #{since}")
        logins = @cloudflare.d1_query(id, "SELECT created_at AS at FROM sessions WHERE created_at >= #{since}")
        [{ group: "Anwender", label: "Konten", env: env, value: counts["accounts"].to_i },
         { group: "Anwender", label: "Aktiv in 7 Tagen", env: env, value: counts["active"].to_i },
         { group: "Anwender", label: "Offene Sitzungen", env: env, value: counts["sessions"].to_i },
         { group: "Anwender", label: "Neue Konten", env: env, series: tally(fresh.map { |r| day_of_ms(r["at"]) }) },
         { group: "Anwender", label: "Anmeldungen", env: env, series: tally(logins.map { |r| day_of_ms(r["at"]) }) }]
      end
    rescue Cloudflare::Error => e
      [{ group: "Anwender", error: e.message }]
    end

    # Changes to the data (commits on main of the data repository) and the open suggestions (pull requests).
    def data
      envs.flat_map do |env|
        repo = @config.data_repo_slug(env)
        commits = @runner.run("gh", "api", "--paginate", "repos/#{repo}/commits?sha=main&per_page=100&since=#{days.first}T00:00:00Z", "--jq", ".[].commit.committer.date")
        open = @runner.run("gh", "pr", "list", "-R", repo, "--state", "open", "--limit", "500", "--json", "number", "--jq", "length")
        next [{ group: "Daten", env: env, error: (commits.ok ? open : commits).err.strip.lines.first.to_s.strip }] unless commits.ok && open.ok

        [{ group: "Daten", label: "Änderungen", env: env, series: tally(commits.out.split.map { |t| t[0, 10] }) },
         { group: "Daten", label: "Offene Vorschläge", env: env, value: open.out.to_i }]
      end
    end

    # Photos put into the bucket (the originals) and the bytes of all its files, by the day they were written.
    def photos
      return [] unless @stores

      envs.flat_map do |env|
        stores = @stores.call(env) or next [{ group: "Fotos", env: env, error: "keys missing" }]

        files = stores[:source].list("files/")
        originals = files.select { |f| File.basename(f[:key]).start_with?("original") }
        bytes = Hash.new(0)
        files.each { |f| bytes[f[:modified].to_s[0, 10]] += f[:size] }
        [{ group: "Fotos", label: "Hochgeladen", env: env, series: tally(originals.map { |f| f[:modified].to_s[0, 10] }) },
         { group: "Fotos", label: "Neuer Speicher", env: env, series: days.map { |d| bytes[d] }, bytes: true }]
      rescue S3::Error => e
        [{ group: "Fotos", env: env, error: e.message }]
      end
    end

    # The sign-in mails (Brevo has one account for all environments).
    def mails
      return [{ group: "Mails · alle Umgebungen", error: "BREVO_INFRA_API_KEY missing" }] unless @brevo

      report = @brevo.daily_mails(days.first, days.last)
      field = ->(*names) { days.map { |d| names.sum { |n| report.dig(d, n).to_i } } }
      [{ group: "Mails · alle Umgebungen", label: "Versendet", series: field.call("requests") },
       { group: "Mails · alle Umgebungen", label: "Zugestellt", series: field.call("delivered") },
       { group: "Mails · alle Umgebungen", label: "Nicht zugestellt", series: field.call("hardBounces", "softBounces", "blocked", "invalid", "error"), bad_above: 0 }]
    rescue Brevo::Error => e
      [{ group: "Mails · alle Umgebungen", error: e.message }]
    end

    private

    def series(rows, field)
      sums = Hash.new(0)
      rows.each { |r| sums[r.dig("dimensions", "date")] += r.dig("sum", field).to_i }
      days.map { |d| sums[d] }
    end

    def tally(dates)
      counts = dates.tally
      days.map { |d| counts[d] || 0 }
    end

    def ms(date) = Time.utc(date.year, date.month, date.day).to_i * 1000

    def day_of_ms(value) = Time.at(value.to_i / 1000).utc.to_date.to_s
  end
end
