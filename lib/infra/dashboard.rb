# frozen_string_literal: true

require "cgi"
require "json"
require "net/http"
require "time"

module Infra
  # `bin/infra dashboard`: one page with the state of everything infra.yaml names, for dev and production. `collect` asks the services (all at the
  # same time, each answer on its own: one that fails is shown as failed, the rest stays); `render` makes the page from what was collected, so it
  # can be tested without the services.
  class Dashboard
    # The apps whose address has the api Worker (or the editor's Worker) behind /api.
    HEALTH = %w[editor photos news calendar].freeze
    SCHEDULED = "schedule"

    def initialize(config, root, runner:, cloudflare:, stores:, plan: nil, usage: nil, http: nil, now: Time.now)
      @config = config
      @root = root
      @runner = runner
      @cloudflare = cloudflare
      @stores = stores # env -> { source:, target: } or nil
      @plan = plan # env -> items of `apply --dry-run`, or nil
      @usage = usage # an Infra::Usage, or nil
      @http = http || method(:net_probe) # [url, …] on one host -> [{ status:, ms: }, …]
      @now = now
    end

    def envs = @config.watched_env_names

    # Everything the page shows: { section => rows }. A probe that fails gives a row with :error.
    def collect
      jobs = {
        sites: -> { sites },
        runs: -> { runs },
        releases: -> { releases },
        data: -> { each_env { |env| artifacts(env) } },
        storage: -> { each_env { |env| storage(env) } },
        sweep: -> { each_env { |env| sweep(env) } },
        d1: -> { each_env { |env| d1(env) } },
        ephemeral: -> { ephemeral },
        open: -> { each_env { |env| open_items(env) } },
        usage: -> { @usage ? @usage.collect : { skipped: true } }
      }
      threads = jobs.transform_values { |job| Thread.new { job.call rescue [{ error: $!.message }] } }
      threads.transform_values(&:value).merge(generated: @now, envs: envs, map_pages: map_pages, map_workers: map_workers)
    end

    # The block for every environment, at the same time.
    def each_env(&block) = envs.map { |env| Thread.new { block.call(env) } }.map(&:value)

    # The parts for the map: the Pages projects (app => host) and the Workers (app => name), as infra.yaml names them for production.
    def map_pages
      env = envs.last
      @config.app_names.select { |app| @config.apps.fetch(app)["pages"] }.to_h { |app| [app, @config.host(app, env) || @config.name(app, :pages, env)] }
    end

    def map_workers
      @config.app_names.select { |app| @config.apps.fetch(app)["worker"] }.to_h { |app| [app, @config.name(app, :worker, envs.last).sub(/-#{envs.last}\z/, "")] }
    end

    def sites
      targets = envs.flat_map do |env|
        @config.app_names.filter_map { |app| (url = @config.url(app, env)) && { app: app, env: env, url: url } }
      end
      # One after the other, not at the same time: requests in parallel threads wait for each other and their times say little.
      targets.map do |target|
        urls = [target[:url]]
        urls << "#{target[:url].chomp('/')}/api/health" if HEALTH.include?(target[:app])
        page, health = probe(urls)
        target.merge(status: page[:status], ms: page[:ms], health: health&.dig(:status))
      end + replaced
    end

    # The sites our apps replace, for comparison: a row of their own ("website (wp)"), in the column of production.
    def replaced
      @config.app_names.filter_map do |app|
        next unless (url = @config.replaces(app))

        page, = probe([url])
        { app: "#{app} (wp)", env: envs.last, url: url, status: page[:status], ms: page[:ms], health: nil, replaced_by: app }
      end
    end

    # The branches whose runs are shown (pull requests and suggestions have their own branches and are left out).
    BRANCHES = %w[main staging dev].freeze

    # The newest run of every workflow on main, staging and dev of every repository (the apps, the data repositories, infra).
    def runs
      repos = (@config.app_names.map { |app| @config.apps.fetch(app).fetch("repo") }.uniq.map { |repo| "#{@config.org}/#{repo}" } +
               envs.map { |env| @config.data_repo_slug(env) } + [@config.infra_repo]).uniq
      repos.map do |repo|
        Thread.new do
          result = @runner.run("gh", "run", "list", "-R", repo, "-L", "40", "--json", "workflowName,conclusion,status,createdAt,event,headBranch,url")
          next [{ repo: repo, error: result.err.strip.lines.first.to_s.strip }] unless result.ok

          JSON.parse(result.out).select { |run| BRANCHES.include?(run["headBranch"]) }.group_by { |run| [run["workflowName"], run["headBranch"]] }.map do |(workflow, branch), list|
            run = list.max_by { |r| r["createdAt"] }
            scheduled = list.select { |r| r["event"] == SCHEDULED }.max_by { |r| r["createdAt"] }
            { repo: repo, workflow: workflow, branch: branch, conclusion: run["conclusion"].to_s, status: run["status"], at: Time.parse(run["createdAt"]),
              url: run["url"], scheduled: scheduled && Time.parse(scheduled["createdAt"]) }
          end
        end
      end.flat_map(&:value).sort_by { |run| [run[:repo].to_s, run[:workflow].to_s, run[:branch].to_s] }
    end

    # How far `staging` is ahead of `main` for the apps that release through it.
    def releases
      @config.app_names.select { |app| @config.apps.fetch(app)["dev_branch"] }.map do |app|
        repo = "#{@config.org}/#{@config.apps.fetch(app).fetch('repo')}"
        result = @runner.run("gh", "api", "repos/#{repo}/compare/main...staging", "--jq", ".ahead_by")
        next { app: app, repo: repo, error: result.err.strip.lines.first.to_s.strip } unless result.ok

        { app: app, repo: repo, ahead: result.out.strip.to_i }
      end
    end

    # When entries.sqlite was built last (the newest commit of the branch `artifacts`).
    def artifacts(env)
      repo = @config.data_repo_slug(env)
      result = @runner.run("gh", "api", "repos/#{repo}/commits/artifacts", "--jq", ".commit.committer.date")
      return { env: env, repo: repo, error: result.err.strip.lines.first.to_s.strip } unless result.ok

      { env: env, repo: repo, built: Time.parse(result.out.strip) }
    end

    def storage(env)
      stores = @stores.call(env) or return { env: env, error: "keys missing" }
      files = stores[:source].list("files/")
      backup = stores[:target].list("")
      newest = ->(prefix) { backup.map { |f| f[:key] }.select { |k| k.start_with?(prefix) }.max }
      gone, = stores[:target].get(Backup::GONE)
      { env: env, bucket: stores[:source].bucket, files: files.size, bytes: files.sum { |f| f[:size] }, backup: stores[:target].bucket,
        backup_files: backup.count { |f| f[:key].start_with?("files/") }, backup_bytes: backup.sum { |f| f[:size] },
        accounts: newest.call("accounts/"), data: newest.call("data/"), gone: gone ? JSON.parse(gone).size : 0 }
    rescue S3::Error => e
      { env: env, error: e.message }
    end

# The nightly clean-up of the store (the cron trigger of the api Worker, editor/api/src/index.ts cleanUp): its last run, and what that run
# deleted, from its log line (Workers Logs keep three days; the analytics of the runs reach less than a week back).
SWEEP_APP = "api"
SWEEP_LOG = "clean-up of the store"

def sweep(env)
  script = @config.name(SWEEP_APP, :worker, env)
  run = @cloudflare.scheduled_runs(script, @now - 6 * 86_400).first
  line = run && @cloudflare.log_lines(script, SWEEP_LOG, @now - 3 * 86_400, @now).find { |l| (l[:at] - run[:at]).abs < 600 }
  counts = line && line[:message].match(/(\d+) of (\d+) pictures deleted, (\d+) left/)
  { env: env, script: script, at: run&.dig(:at), status: run&.dig(:status), cpu_ms: run&.dig(:cpu_ms),
    deleted: counts && counts[1].to_i, total: counts && counts[2].to_i, left: counts && counts[3].to_i }
rescue Cloudflare::Error => e
  { env: env, script: script, error: e.message }
end

    def d1(env)
      name = @config.name("id", :d1, env)
      id = @cloudflare.d1_id(name) or return { env: env, name: name, error: "missing" }
      info = @cloudflare.d1_info(id)
      { env: env, name: name, bytes: info["file_size"].to_i, tables: info["num_tables"].to_i }
    rescue Cloudflare::Error => e
      { env: env, name: name, error: e.message }
    end

    # The Workers of the short-lived environments (pull requests, developers) that are still there.
    def ephemeral
      @cloudflare.worker_scripts.grep(/-(?:pr-\d+|local-[a-z0-9-]+)\z/).sort.map { |name| { name: name } }
    end

    def open_items(env)
      return { env: env, skipped: true } unless @plan

      items = @plan.call(env)
      { env: env, ok: items.count { |item| item.status == :ok }, items: items.reject { |item| item.status == :ok }.map { |item| { status: item.status, kind: item.kind, title: item.title, detail: item.detail } } }
    rescue StandardError => e
      { env: env, error: e.message }
    end

    # --- the page ---

    def self.render(data, tokens: nil)
      Page.new(data, tokens).html
    end

    private

    def probe(urls)
      @http.call(urls)
    rescue StandardError => e
      urls.map { { status: e.class.name.split("::").last } }
    end

    # The addresses of one host over one connection. A first request opens it (DNS, TCP, TLS: about the same everywhere, so not shown); then
    # each address is asked again on the open connection, and `ms` is the time until its whole answer is downloaded.
    def net_probe(urls, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      uri = URI(urls.first)
      ms = ->(since) { ((clock.call - since) * 1000).round }
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 10) do |http|
        http.request(Net::HTTP::Get.new(uri.request_uri))
        urls.map do |url|
          at = clock.call
          status = http.request(Net::HTTP::Get.new(URI(url).request_uri)).code.to_i
          { status: status, ms: ms.call(at) }
        end
      end
    end

    # The HTML of the dashboard: a map of the parts and how they hang together, then one table per section.
    class Page
      def initialize(data, tokens)
        @d = data
        @tokens = tokens
      end

      def html
        <<~HTML
          <!DOCTYPE html>
          <html lang="de">
          <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Infra · Schnackenburg</title>
          <style>
          #{@tokens}
          #{CSS}
          </style>
          </head>
          <body>
          <header><h1>Infra</h1><p class="meta">#{h(@d[:generated].localtime.strftime('%-d.%-m.%Y, %H:%M'))}</p></header>
          <section><h2>Übersicht</h2>#{map}</section>
          #{sites}
          #{usage}
          #{runs}
          #{releases}
          #{data}
          #{storage}
          #{sweep}
          #{d1}
          #{open_items}
          #{ephemeral}
          </body>
          </html>
        HTML
      end

      CSS = <<~CSS
        * { box-sizing: border-box; }
        body { margin: 0 auto; max-width: 1200px; padding: var(--space-6, 32px) var(--space-5, 24px); font: 14px/1.45 var(--font-body, system-ui, sans-serif);
               background: var(--background, #f5f5f5); color: var(--foreground, #18181b); }
        header { display: flex; align-items: baseline; gap: var(--space-4, 16px); margin-bottom: var(--space-5, 24px); }
        h1 { font-size: 28px; line-height: 1.2; margin: 0; }
        h2 { font-size: 18px; line-height: 1.3; margin: 0 0 var(--space-3, 12px); }
        .meta, .muted { color: var(--muted, #6b6b73); margin: 0; }
        section { background: var(--surface, #fff); border: 1px solid var(--border, #e4e4e7); border-radius: var(--radius-xl, 12px);
                  padding: var(--space-5, 24px); margin-bottom: var(--space-5, 24px); overflow-x: auto; }
        table { border-collapse: collapse; width: 100%; }
        th, td { text-align: left; padding: 6px 12px 6px 0; border-top: 1px solid var(--border, #e4e4e7); vertical-align: top; white-space: nowrap; }
        th { font-weight: 600; color: var(--muted, #6b6b73); border-top: 0; }
        td.wrap { white-space: normal; }
        .num { text-align: right; font-variant-numeric: tabular-nums; }
        a { color: inherit; }
        .s { display: inline-block; white-space: nowrap; }
        .s::before { content: ""; display: inline-block; width: 8px; height: 8px; margin-right: 6px; vertical-align: 0.05em; border-radius: 50%; background: var(--muted, #6b6b73); }
        .ok::before { background: #4f8a2a; } .bad::before { background: var(--danger, #b14434); } .warn::before { background: #d9a400; }
        svg { display: block; width: 100%; height: auto; min-width: 760px; }
        svg .node rect { fill: var(--surface, #fff); stroke: var(--border, #d4d4d8); stroke-width: 1.5; }
        svg .node.ok rect { stroke: #4f8a2a; } svg .node.bad rect { stroke: var(--danger, #b14434); } svg .node.warn rect { stroke: #d9a400; }
        svg .node text { font: 13px var(--font-body, system-ui, sans-serif); fill: var(--foreground, #18181b); }
        svg .node text.sub { fill: var(--muted, #6b6b73); font-size: 11px; }
        svg .col { font: 600 11px var(--font-body, system-ui, sans-serif); fill: var(--muted, #6b6b73); letter-spacing: .04em; text-transform: uppercase; }
        svg .edge { fill: none; stroke: #a1a1aa; stroke-width: 1.2; }
        svg .edge.back { stroke-dasharray: 4 4; }
        tr.group th { color: var(--foreground, #18181b); padding-top: 18px; border-top: 0; }
        table.usage th.env { border-bottom: 1px solid var(--border, #e4e4e7); }
        table.usage td.gap { padding-right: 32px; }
        svg.spark { display: inline-block; width: 120px; min-width: 0; height: 24px; vertical-align: middle; }
        svg.spark rect { fill: var(--muted, #6b6b73); } svg.spark rect.zero { fill: var(--border, #e4e4e7); }
        svg.spark rect:hover { fill: var(--foreground, #18181b); }
      CSS

      private

      def h(text) = CGI.escapeHTML(text.to_s)

      def envs = @d[:envs]

      def age(time)
        return "–" unless time

        minutes = ((@d[:generated] - time) / 60).round
        return "vor #{minutes} min" if minutes < 60
        return "vor #{(minutes / 60.0).round} h" if minutes < 48 * 60

        "vor #{(minutes / 1440.0).round} Tagen"
      end

      def size(bytes)
        return "–" unless bytes
        return "0" if bytes.zero?

        value, unit = bytes >= 1e9 ? [bytes / 1e9, "GB"] : bytes >= 1e6 ? [bytes / 1e6, "MB"] : [bytes / 1e3, "kB"]
        "#{value.round(1).to_s.tr(".", ",")} #{unit}"
      end

      def dot(kind, text) = %(<span class="s #{kind}">#{h(text)}</span>)

      def section(title, body) = "<section><h2>#{h(title)}</h2>#{body}</section>"

      def table(head, rows)
        cells = ->(row, tag) { row.map { |cell| cell.is_a?(Array) ? %(<#{tag} class="#{cell[1]}">#{cell[0]}</#{tag}>) : "<#{tag}>#{cell}</#{tag}>" }.join }
        "<table><thead><tr>#{cells.call(head, 'th')}</tr></thead><tbody>#{rows.map { |row| "<tr>#{cells.call(row, 'td')}</tr>" }.join}</tbody></table>"
      end

      def failed(rows) = rows.select { |row| row[:error] && !row[:env] && !row[:repo] && !row[:app] }

      def http_kind(status) = status.is_a?(Integer) && status < 400 ? "ok" : "bad"

      # The worst state of the addresses of an app over the environments, for the map.
      def app_state(app)
        rows = Array(@d[:sites]).select { |s| s[:app] == app }
        return nil if rows.empty?
        return "bad" if rows.any? { |s| http_kind(s[:status]) == "bad" || (s[:health] && http_kind(s[:health]) == "bad") }

        "ok"
      end

      def sites
        rows = Array(@d[:sites])
        apps = rows.map { |s| s[:app] }.uniq
        body = table(["App", *envs.map { |env| h(env) }], apps.map do |app|
          [h(app), *envs.map do |env|
            s = rows.find { |r| r[:app] == app && r[:env] == env }
            next "–" unless s

            health = s[:health] ? " · /api/health #{dot(http_kind(s[:health]), s[:health])}" : ""
            %(<a href="#{h(s[:url])}">#{dot(http_kind(s[:status]), s[:status])}</a> <span class="muted">#{s[:ms] ? "#{number(s[:ms])} ms" : ''}</span>#{health})
          end]
        end)
        section("Erreichbarkeit", body)
      end

      def run_kind(run)
        return "warn" unless run[:status] == "completed"

        { "success" => "ok", "skipped" => "", "cancelled" => "warn" }.fetch(run[:conclusion], "bad")
      end

      def runs
        rows = Array(@d[:runs])
        body = table(["Repository", "Workflow", "Branch", "Letzter Lauf", "Ergebnis", "Letzter geplanter Lauf"], rows.map do |run|
          next [h(run[:repo]), [h(run[:error]), "wrap"], "", "", dot("bad", "Fehler"), ""] if run[:error]

          result = run[:status] == "completed" ? (run[:conclusion].empty? ? "–" : run[:conclusion]) : run[:status]
          [h(run[:repo].split("/").last), h(run[:workflow]), h(run[:branch]), %(<a href="#{h(run[:url])}">#{h(age(run[:at]))}</a>), dot(run_kind(run), result), h(run[:scheduled] ? age(run[:scheduled]) : "–")]
        end)
        section("Workflows", body)
      end

      def releases
        rows = Array(@d[:releases])
        body = table(["App", ["staging vor main", "num"]], rows.map do |r|
          next [h(r[:app]), [h(r[:error]), "wrap"]] if r[:error]

          [h(r[:app]), [dot(r[:ahead].zero? ? "ok" : "warn", "#{r[:ahead]} #{r[:ahead] == 1 ? 'Commit' : 'Commits'}"), "num"]]
        end)
        section("Releases", body)
      end

      def data
        rows = Array(@d[:data])
        body = table(["Umgebung", "Repository", "entries.sqlite gebaut"], rows.map do |r|
          next [h(r[:env]), h(r[:repo]), [h(r[:error]), "wrap"]] if r[:error]

          stale = (@d[:generated] - r[:built]) > 26 * 3600
          [h(r[:env]), h(r[:repo]), dot(stale ? "warn" : "ok", age(r[:built]))]
        end)
        section("Daten", body)
      end

      def storage
        rows = Array(@d[:storage])
        body = table(["Umgebung", "Bucket", ["Dateien", "num"], ["Größe", "num"], "Sicherung", ["Dateien", "num"], ["Größe", "num"], "Konten", "Daten", ["Entfernt", "num"]], rows.map do |r|
          next [h(r[:env]), [h(r[:error]), "wrap"], "", "", "", "", "", "", "", ""] if r[:error]

          day = ->(key) { key ? File.basename(key).sub(/\..*\z/, "") : "–" }
          fresh = ->(key) { key && day.call(key) >= (@d[:generated] - 2 * 86_400).strftime("%F") ? "ok" : "bad" }
          complete = r[:backup_files] >= r[:files] ? "ok" : "warn"
          [h(r[:env]), h(r[:bucket]), [h(r[:files]), "num"], [size(r[:bytes]), "num"], h(r[:backup]), [dot(complete, r[:backup_files]), "num"],
           [size(r[:backup_bytes]), "num"], dot(fresh.call(r[:accounts]), day.call(r[:accounts])), dot(fresh.call(r[:data]), day.call(r[:data])), [h(r[:gone]), "num"]]
        end)
        section("Speicher", body)
      end

  def sweep
    rows = Array(@d[:sweep])
    body = table(["Umgebung", "Worker", "Zuletzt", ["Rechenzeit", "num"], ["Gelöscht", "num"], ["Übrig", "num"]], rows.map do |r|
      next [h(r[:env]), h(r[:script]), [dot("bad", r[:error]), "wrap"], "", "", ""] if r[:error]
      next [h(r[:env]), h(r[:script]), dot("bad", "kein Lauf in 6 Tagen"), "", "", ""] unless r[:at]

      kind = r[:status] != "success" ? "bad" : (@d[:generated] - r[:at]) > 26 * 3600 ? "warn" : "ok"
      deleted = r[:deleted] ? "#{number(r[:deleted])} von #{number(r[:total])}" : "–"
      left = r[:left] ? dot(r[:left].zero? ? "ok" : "warn", number(r[:left])) : "–"
      [h(r[:env]), h(r[:script]), dot(kind, r[:status] == "success" ? age(r[:at]) : "#{age(r[:at])}: #{r[:status]}"), ["#{number(r[:cpu_ms])} ms", "num"], [h(deleted), "num"], [left, "num"]]
    end)
    section("Aufräumen", body)
  end

      def d1
        rows = Array(@d[:d1])
        body = table(["Umgebung", "Datenbank", ["Größe", "num"], ["Tabellen", "num"]], rows.map do |r|
          next [h(r[:env]), h(r[:name]), [dot("bad", r[:error]), "wrap"], ""] if r[:error]

          [h(r[:env]), h(r[:name]), [size(r[:bytes]), "num"], [h(r[:tables]), "num"]]
        end)
        section("D1", body)
      end

      def open_items
        rows = Array(@d[:open])
        return "" if rows.all? { |r| r[:skipped] }

        body = rows.map do |r|
          next "<p>#{h(r[:env])}: #{dot('bad', r[:error])}</p>" if r[:error]
          next "<p>#{h(r[:env])}: #{dot('ok', "#{r[:ok]} ok")}</p>" if r[:items].empty?

          "<p>#{h(r[:env])}: #{r[:ok]} ok</p>" + table(%w[Status Art Was Hinweis], r[:items].map do |i|
            [dot(i[:status] == :manual ? "bad" : "warn", i[:status]), h(i[:kind]), h(i[:title]), [h(i[:detail]), "wrap"]]
          end)
        end.join
        section("Offen (apply --dry-run)", body)
      end

      # One row per metric, dev and production side by side; a metric of all environments (mails, all Workers) fills the first block.
      def usage
        u = @d[:usage]
        return section("Nutzung", %(<p class="muted">#{h(u.first[:error])}</p>)) if u.is_a?(Array)
        return "" if u[:skipped]

        days = u[:days]
        width = 1 + envs.size * 4
        rows = []
        u[:rows].group_by { |r| r[:group] }.each do |group, list|
          rows << %(<tr class="group"><th colspan="#{width}">#{h(group)}</th></tr>)
          list.select { |r| r[:error] }.each { |r| rows << %(<tr><td>#{h(r[:env])}</td><td colspan="#{width - 1}">#{dot('bad', r[:error])}</td></tr>) }
          list.reject { |r| r[:error] }.group_by { |r| r[:label] }.each do |label, same|
            label = "#{label} (Grenze #{number(same.first[:limit])} am Tag)" if same.first[:limit]
            blocks = same.first[:env] ? envs.map { |env| same.find { |r| r[:env] == env } } : [same.first] + [nil] * (envs.size - 1)
            rows << %(<tr><td>#{h(label)}</td>#{blocks.map { |r| usage_cells(r, days) }.join}</tr>)
          end
        end
        sub = %w[Heute 7\ Tage 30\ Tage].map { |t| %(<th class="num">#{t}</th>) }.join + "<th>Verlauf</th>"
        head = %(<tr><th></th>#{envs.map { |env| %(<th colspan="4" class="env">#{h(env)}</th>) }.join}</tr><tr><th>Kennzahl</th>#{sub * envs.size}</tr>)
        section("Nutzung", %(<table class="usage"><thead>#{head}</thead><tbody>#{rows.join}</tbody></table>))
      end

      def usage_cells(r, days)
        return %(<td></td><td></td><td></td><td class="gap"></td>) unless r
        return %(<td colspan="4" class="muted gap">nicht eingerichtet</td>) if r[:missing]
        return %(<td class="num">#{number(r[:value])}</td><td></td><td></td><td class="gap"></td>) unless r[:series]

        s = r[:series]
        fmt = ->(n) { r[:bytes] ? size(n) : number(n) }
        week = s.last(7).sum
        week_cell = r[:bad_above] && week > r[:bad_above] ? dot("bad", fmt.call(week)) : fmt.call(week)
        today = r[:limit] ? dot(s.max > r[:limit] * 0.8 ? "warn" : "ok", fmt.call(s.last)) : fmt.call(s.last)
        %(<td class="num">#{today}</td><td class="num">#{week_cell}</td><td class="num">#{fmt.call(s.sum)}</td><td class="gap">#{spark(s, days, r[:bytes])}</td>)
      end

      def number(n) = n.to_i.to_s.reverse.scan(/\d{1,3}/).join(".").reverse

      # Thirty bars, one per day, the highest at full height; the date and figure of a bar show on hover.
      def spark(series, days, bytes)
        top = [series.max, 1].max
        bars = series.each_with_index.map do |n, i|
          height = n.zero? ? 1 : [(n * 22.0 / top).round(1), 2].max
          %(<rect#{n.zero? ? ' class="zero"' : ''} x="#{i * 4}" y="#{24 - height}" width="3" height="#{height}" rx="1"><title>#{h(Date.parse(days[i]).strftime('%-d.%-m.'))}: #{h(bytes ? size(n) : number(n))}</title></rect>)
        end
        %(<svg class="spark" viewBox="0 0 120 24" role="img" aria-label="Verlauf 30 Tage">#{bars.join}</svg>)
      end

      def ephemeral
        rows = Array(@d[:ephemeral])
        body = rows.empty? ? %(<p class="muted">Keine</p>) : table(["Worker"], rows.map { |r| [r[:error] ? dot("bad", r[:error]) : h(r[:name])] })
        section("Kurzlebige Umgebungen", body)
      end

      # The parts in columns, left to right in the direction the requests go; an edge is a request or a copy.
      W = 190
      NODE_H = 46
      def map
        state = ->(app) { app_state(app) }
        storage_state = Array(@d[:storage]).any? { |r| r[:error] } ? "bad" : "ok"
        d1_state = Array(@d[:d1]).any? { |r| r[:error] } ? "bad" : "ok"
        pages = @d.fetch(:map_pages)
        workers = @d.fetch(:map_workers)
        columns = [
          ["Besucher", [[:visitors, "Browser", "Seiten und Editor", nil]]],
          ["Pages", pages.map { |app, host| [:"page_#{app}", app, host, state.call(app)] }],
          ["Worker", workers.map { |app, name| [:"worker_#{app}", app, name, app == "id" ? state.call("id") : state.call(app == "api" ? "photos" : app)] }],
          ["Daten", [[:brevo, "Brevo", "Anmelde-Mails", nil], [:d1, "D1", "Konten von id", d1_state],
                     [:bucket, "Hetzner", "Fotos (Bucket)", storage_state], [:repos, "GitHub", "Daten-Repositories", nil]]],
          ["Bau und Sicherung", [[:scaleway, "Scaleway", "Sicherung (Glacier)", storage_state], [:actions, "GitHub Actions", "Seiten bauen, Sicherung", nil]]]
        ]
        gap_x = 60
        width = columns.size * W + (columns.size - 1) * gap_x
        rows = columns.map { |_, nodes| nodes.size }.max
        height = 40 + rows * (NODE_H + 18) + 60
        at = {}
        columns.each_with_index do |(_, nodes), c|
          x = c * (W + gap_x)
          top = 40 + (rows - nodes.size) * (NODE_H + 18) / 2.0
          nodes.each_with_index { |(id, *), r| at[id] = [x, top + r * (NODE_H + 18)] }
        end
        # The backup and the builds level with what they copy from, so those lines run straight.
        at[:scaleway] = [at[:scaleway][0], at[:bucket][1]]
        at[:actions] = [at[:actions][0], at[:repos][1]]
        edges = []
        pages.each_key { |app| edges << [:visitors, :"page_#{app}"] }
        behind = { "photos" => "api", "news" => "api", "calendar" => "api", "editor" => "editor", "id" => "id" }
        pages.each_key { |app| (w = behind[app]) && workers.key?(w) && edges << [:"page_#{app}", :"worker_#{w}"] }
        edges += [%i[worker_api worker_id], %i[worker_api worker_editor], %i[worker_id d1], %i[worker_id brevo], %i[worker_editor repos], %i[worker_api repos],
                  %i[worker_editor bucket], %i[worker_api bucket], %i[repos actions], %i[bucket scaleway], %i[actions scaleway]]
        back = [[:actions, :"page_#{pages.keys.last}"]] # the sites are built by Actions (one edge for all of them)
        svg_edges = edges.filter_map { |from, to| at[from] && at[to] && edge(at[from], at[to], false) }
        svg_edges += back.filter_map { |from, to| at[from] && at[to] && edge(at[from], at[to], true, height) }
        heads = columns.each_with_index.map { |(title, _), c| %(<text class="col" x="#{c * (W + gap_x)}" y="16">#{h(title)}</text>) }
        nodes = columns.flat_map { |_, list| list }.map do |id, label, sub, kind|
          x, y = at[id]
          %(<g class="node #{kind}" transform="translate(#{x.round},#{y.round})"><rect width="#{W}" height="#{NODE_H}" rx="10"/>) +
            %(<text x="12" y="19">#{h(label)}</text><text class="sub" x="12" y="35">#{h(sub)}</text></g>)
        end
        %(<svg viewBox="-2 0 #{width + 50} #{height}" role="img" aria-label="Wie die Teile zusammenhängen">#{heads.join}#{svg_edges.join}#{nodes.join}</svg>)
      end

      def edge(from, to, back, height = nil)
        if back
          x1, y1 = from[0] + W / 2, from[1] + NODE_H
          x2, y2 = to[0] + W / 2, to[1] + NODE_H
          low = height - 12
          return %(<path class="edge back" d="M#{x1},#{y1.round} C#{x1},#{low} #{x2},#{low} #{x2},#{y2.round}"/>)
        end
        x1, y1 = from[0] + W, from[1] + NODE_H / 2.0
        x2, y2 = to[0], to[1] + NODE_H / 2.0
        if x2 <= x1 # same column: down the right side
          x2 = to[0] + W
          return %(<path class="edge" d="M#{x1},#{y1.round} C#{x1 + 40},#{y1.round} #{x2 + 40},#{y2.round} #{x2},#{y2.round}"/>)
        end
        mid = (x1 + x2) / 2.0
        %(<path class="edge" d="M#{x1},#{y1.round} C#{mid},#{y1.round} #{mid},#{y2.round} #{x2},#{y2.round}"/>)
      end
    end
  end
end
