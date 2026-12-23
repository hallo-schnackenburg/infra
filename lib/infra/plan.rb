# frozen_string_literal: true

require "json"
require "pathname"
require "securerandom"
require "resolv"
require "stringio"

module Infra
  # What exists at Cloudflare and GitHub against what infra.yaml demands, for one environment: a list of Items, each `ok` (there), `create` (will be
  # made by apply), `sync` (a file will be written) `wait` (nothing to make, but something outside must become true first) or `manual` (only a person can do it; the text says what exactly).
  # Reading changes nothing; only `apply` runs the actions of the items, one after the other, and stops at the first failure. An item can have
  # a `ready` check (nil when satisfied, else a sentence on what is awaited; it may also nudge the service). After the actions, apply checks all
  # of them again and again, without end, until each is satisfied; the person stops it with Ctrl-C.
  class Plan
    Item = Struct.new(:kind, :status, :title, :detail, :commands, :dir, :action, :ready, :group, keyword_init: true)
    # The checks and actions that belong together, in the order they are printed: [name, methods, groups that must be done first]. Groups look at
    # things independent of each other at the same time, and apply runs the groups at the same time too, except that a group waits for the ones it
    # names; the items of one group go one after the other.
    GROUPS = [
      [:pages, %i[pages_projects domains], []],
      [:d1, %i[d1], []],
      [:rulesets, %i[rulesets], []],
      [:repo_secrets, %i[repo_secrets], []],
      [:dns, %i[dns], [:pages]],
      [:bucket, %i[bucket], []],
      [:github_app, %i[github_app github_app_webhook], []],
      [:github_apps, %i[github_apps], %i[data_repo]],
      [:secrets, %i[secrets], %i[pages d1]],
      [:backup, %i[backup], []],
      [:e2e, %i[e2e_secrets], %i[secrets data_repo]],
      [:analytics, %i[analytics], []],
      [:mail, %i[mail_domain], []],
      [:data_repo, %i[data_repo], []]
    ].freeze
    # What the line of a group is called while apply looks at it.
    LABELS = { pages: "Pages", d1: "D1", rulesets: "Rulesets", repo_secrets: "Actions secrets", dns: "DNS", bucket: "Bucket", github_app: "GitHub App",
               github_apps: "Other GitHub Apps", secrets: "Worker secrets", mail: "Mail", data_repo: "Data repository", backup: "Backup", e2e: "End-to-end tests",
               analytics: "Web Analytics" }.freeze
    # What a short-lived environment (pr-<n>, local-<name>) has of its own; the rest of the list belongs to dev and production.
    EPHEMERAL_GROUPS = %i[d1 secrets data_repo].freeze
    # What belongs to no app: left out when only some apps are asked for.
    GLOBAL_GROUPS = %i[bucket github_app github_apps mail backup data_repo].freeze
    UUID = /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/

    attr_reader :items, :failures, :skipped

    # What infra may hand on to the repositories: the variables of .env and the deploy app made by `bin/infra deploy-app`.
    def self.credentials
      ENV.to_h.merge(DeployApp.credentials(File.join(ROOT, ".secrets")))
    end

    def initialize(config, root, env, cloudflare: nil, github: nil, dnsimple: nil, brevo: nil, s3: ->(settings) { S3.new(**settings) }, runner: Runner.new, steps: Steps.new(StringIO.new),
                   dns_visible: Plan.public_dns, sleeper: ->(seconds) { sleep(seconds) }, wait_every: 15, only: nil, jobs: 6, credentials: Plan.credentials,
                   github_app: ->(slug, client_id, private_key) { GitHubApp.new(slug: slug, client_id: client_id, private_key: private_key) })
      @config = config
      @root = root
      @env = env
      @cloudflare = cloudflare
      @github = github
      @dnsimple = dnsimple
      @brevo = brevo
      @s3 = s3
      @steps = steps # shows what goes on
      @runner = runner
      @dns_visible = dns_visible
      @sleeper = sleeper
      @wait_every = wait_every
      @only = only
      @credentials = credentials
      @github_app = github_app
      @ephemeral = config.ephemeral?(env)
      @jobs = jobs
      @items = []
      @failures = []
      @skipped = []
      @lock = Mutex.new
      @generated = {}
    end

    # Asks two public resolvers whether a record is out there (what Brevo sees), not only whether DNSimple holds it.
    def self.public_dns
      lambda do |host, type, value|
        resolver = Resolv::DNS.new(nameserver: %w[1.1.1.1 8.8.8.8])
        found = if type == "CNAME"
                  resolver.getresources(host, Resolv::DNS::Resource::IN::CNAME).map { |r| r.name.to_s }
                else
                  resolver.getresources(host, Resolv::DNS::Resource::IN::TXT).map { |r| r.strings.join }
                end
        found.map { |f| f.delete_prefix('"').delete_suffix('"').chomp(".") }.include?(value.delete_prefix('"').delete_suffix('"').chomp("."))
      rescue Resolv::ResolvError, SystemCallError
        false
      end
    end

    # Looks at everything, the groups at the same time (at most `jobs`); the items come out in the fixed order of GROUPS.
    def build
      @items = []
      groups = GROUPS.select { |name, _, _| !@ephemeral || EPHEMERAL_GROUPS.include?(name) }
      groups = groups.reject { |name, _, _| @only && GLOBAL_GROUPS.include?(name) && !(@ephemeral && name == :data_repo) }
      groups = groups.reject { |name, _, _| name == :data_repo && @only && !@only.include?(@config.data_repo_app) }
      found = {}
      errors = {}
      queue = Queue.new
      groups.each { |group| queue << group }
      workers = Array.new([@jobs, groups.size].min) do
        Thread.new do
          loop do
            name, methods, = begin
              queue.pop(true)
            rescue ThreadError
              break
            end
            Thread.current[:group] = name
            Thread.current[:items] = []
            Thread.current[:line] = line = @steps.start(LABELS.fetch(name))
            begin
              methods.each { |method| send(method) }
              summary(line, Thread.current[:items])
            rescue StandardError => e
              line.failed
              @lock.synchronize { errors[name] = e }
            end
            @lock.synchronize { found[name] = Thread.current[:items] }
          end
        end
      end
      workers.each(&:join)
      first = groups.map(&:first).find { |name| errors[name] }
      raise errors.fetch(first) if first

      groups.each { |name, _, _| @items.concat(found.fetch(name, [])) }
      self
    end

    def pending = items.select { |item| %i[create sync wait].include?(item.status) }

    # Runs the actions, the groups at the same time (a group waits for the groups it names, and is skipped when one of them failed), the items of a
    # group one after the other; a failure stops only its own group and what waits for it. Then waits for the `ready` checks of all items, together.
    # `waiting` is called with the items still awaited and their sentences, once per round. Returns [done, the first item that failed, its error]; `failures` and `skipped` hold all of them.
    def apply(waiting: ->(_awaited, _every) {})
      done = []
      @failures = []
      @skipped = []
      by_group = pending.select(&:action).group_by(&:group)
      names = GROUPS.map(&:first).select { |name| by_group.key?(name) }
      after = GROUPS.to_h { |name, _, deps| [name, deps] }
      tokens = Queue.new
      @jobs.times { tokens << true }
      outcome = {}
      threads = {}
      names.each do |name|
        threads[name] = Thread.new do
          after.fetch(name).each { |dependency| threads[dependency]&.join }
          blocked = after.fetch(name).find { |dependency| by_group.key?(dependency) && outcome[dependency] != :ok }
          if blocked
            @lock.synchronize do
              @skipped.concat(by_group.fetch(name))
              outcome[name] = :blocked
            end
            next
          end
          tokens.pop
          begin
            by_group.fetch(name).each_with_index do |item, index|
              @steps.step("#{item.kind} #{item.title}") do
                item.action.call
                nil
              end
              @lock.synchronize { done << item }
            rescue StandardError => e
              @lock.synchronize do
                @failures << [item, e]
                @skipped.concat(by_group.fetch(name)[(index + 1)..])
                outcome[name] = :failed
              end
              break
            end
            outcome[name] ||= :ok
          ensure
            tokens << true
          end
        end
      end
      threads.each_value(&:join)
      order = ->(item) { @items.index(item) || 0 }
      done.sort_by!(&order)
      @failures.sort_by! { |item, _| order.call(item) }
      return [done, @failures.first[0], @failures.first[1]] unless @failures.empty?

      open = pending.select(&:ready)
      current = nil
      lines = {}
      until open.empty?
        awaited = open.to_h { |item| [(current = item), item.ready.call] }.compact
        open -= (open - awaited.keys)
        (lines.keys - open).each { |item| lines.delete(item).done("#{item.kind} #{item.title} is in place") }
        break if open.empty?

        @steps.note("Waiting; checked every #{@wait_every} s. Ctrl-C stops, apply can be run again at any time.") if lines.empty?
        awaited.each { |item, reason| (lines[item] ||= @steps.start("#{item.kind} #{item.title}")).detail = reason }
        waiting.call(awaited, @wait_every)
        @sleeper.call(@wait_every)
      end
      done.concat(pending.select { |item| item.ready && !item.action })
      [done, nil, nil]
    rescue StandardError => e
      @steps.stop
      [done, current, e]
    end

    private

    # What the group does at the moment, next to its name.
    def say(message) = Thread.current[:line]&.detail = message

    # The final line of a group that was looked at: how many things are there and how many are not.
    def summary(line, items)
      return line.discard if items.empty?

      count = ->(*statuses) { items.count { |item| statuses.include?(item.status) } }
      parts = { "ok" => count.(:ok), "for apply" => count.(:create, :sync, :wait), "by hand" => count.(:manual), "after the deploy" => count.(:later) }
      line.done(line.text.ljust(LABELS.values.map(&:size).max), detail: parts.filter_map { |name, n| "#{n} #{name}" if n.positive? }.join(", "),
                                                               mark: parts["ok"] == items.size ? :ok : :todo)
    end

    # `commands` are the lines a person can run instead of apply (in `dir`, relative to the folder of the repositories, if given).
    def add(kind, status, title, detail = nil, commands: [], dir: nil, ready: nil, &action)
      (Thread.current[:items] || @items) << Item.new(kind: kind, status: status, title: title, detail: detail, commands: commands, dir: dir, action: action, ready: ready,
                                                      group: Thread.current[:group])
    end

    # The apps asked for with --only, else all.
    def scoped_apps
      @only ? @config.app_names & @only : @config.app_names
    end

    # An app with `hosts_in` exists only in those environments.
    def pages_apps
      scoped_apps.select do |app|
        limit = @config.apps.fetch(app)["hosts_in"]
        @config.name(app, :pages, @env) && (limit.nil? || limit.include?(@env))
      end
    end

    def pages_projects
      return add("pages", :manual, "Pages projects", "CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN are not set: not looked at") unless @cloudflare

      say("Cloudflare: listing the Pages projects")
      @existing_projects = @cloudflare.pages_projects
      pages_apps.each do |app|
        name = @config.name(app, :pages, @env)
        if @existing_projects.include?(name)
          add("pages", :ok, name)
        else
          add("pages", :create, name, "Pages project, production branch main",
              commands: ["npx wrangler pages project create #{name} --production-branch main"]) do
            @cloudflare.create_pages_project(name)
            @existing_projects << name
          end
        end
      end
    end

    def domains
      return unless @cloudflare

      pages_apps.each do |app|
        host = @config.host(app, @env)
        next unless host

        project = @config.name(app, :pages, @env)
        say("Cloudflare: domains of #{project}") if @existing_projects.include?(project)
        present = @existing_projects.include?(project) ? @cloudflare.pages_domain_states(project) : {}
        if present.key?(host)
          domain_item(project, host, present.fetch(host))
        else
          holder = stale_domain_holder(host)
          detail = holder ? "custom domain of the Pages project (moved from #{holder}, which is not in infra.yaml)" : "custom domain of the Pages project"
          add("domain", :create, "#{host} at #{project}", detail,
              commands: [%(curl -X POST "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/pages/projects/#{project}/domains" ) +
                         %(-H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" --data '{"name":"#{host}"}')]) do
            @cloudflare.remove_pages_domain(holder, host) if holder
            @cloudflare.add_pages_domain(project, host)
          end
        end
      end
    end

    # A domain belongs to one Pages project only. A project that is not in infra.yaml (an old name) that still holds the host must give it up first.
    def stale_domain_holder(host)
      managed = @config.apps.keys.flat_map { |app| @config.env_names.map { |env| @config.name(app, :pages, env) } }.compact
      (@existing_projects - managed).find { |other| @cloudflare.pages_domains(other).include?(host) }
    end

    # A domain that Cloudflare has not validated yet has no certificate: the address answers nothing over TLS (the smoke test of a deploy fails).
    # It is a wait (initializing, pending: minutes to hours after the DNS record points to the project), or something to look at (error and the like).
    PENDING_DOMAIN = %w[initializing pending].freeze

    def domain_item(project, host, state)
      title = "#{host} at #{project}"
      return add("domain", :ok, title) if state[:status].nil? || state[:status] == "active"

      detail = "Cloudflare says #{state[:status]}#{": #{state[:message]}" if state[:message]}"
      unless PENDING_DOMAIN.include?(state[:status])
        return add("domain", :sync, title, "#{detail}; validate again (a try before the DNS record existed stays in error)") do
          @cloudflare.retry_pages_domain(project, host)
        end
      end

      add("domain", :wait, title, "#{detail}: no certificate yet, the address does not answer over TLS until it is active", ready: lambda {
        now = @cloudflare.pages_domain_states(project)[host]
        now.nil? || now[:status] == "active" ? nil : "Cloudflare: #{host} is still #{now[:status]}#{": #{now[:message]}" if now[:message]}"
      })
    end

    # The D1 databases: made with wrangler (it prints the id), and the id written into wrangler.toml of the app.
    def d1
      scoped_apps.each do |app|
        name = @config.name(app, :d1, @env)
        next unless name

        dir = @config.repo_dir(app, @root)
        say("wrangler: listing the D1 databases (#{app})")
        listed = @runner.run("npx", "wrangler", "d1", "list", "--json", chdir: dir)
        unless listed.ok
          add("d1", :manual, name, "wrangler d1 list failed (#{listed.err.strip.lines.first.to_s.strip}); in #{app}/ run: npx wrangler d1 list")
          next
        end
        begin
          found = JSON.parse(listed.out).find { |db| (db["name"] || db["database_name"]) == name }
        rescue JSON::ParserError
          add("d1", :manual, name, "the answer of wrangler d1 list --json is not JSON; in #{app}/ run: npx wrangler d1 list")
          next
        end
        id = found && (found["uuid"] || found["database_id"])
        if id && @ephemeral
          add("d1", :ok, name)
        elsif id
          sync_database_id(app, name, id, dir)
        else
          add("d1", :create, name, @ephemeral ? "D1 database (a short-lived one: its id is read when it is deployed)" : "D1 database, its database_id is written into #{app}/wrangler.toml",
              commands: ["npx wrangler d1 create #{name}"], dir: "#{@config.apps.fetch(app).fetch('repo')}/") do
            created = @runner.run("npx", "wrangler", "d1", "create", name, chdir: dir)
            raise "wrangler d1 create #{name} failed: #{created.err.strip}" unless created.ok

            new_id = created.out[UUID] or raise "no database_id in the answer of wrangler d1 create #{name}"
            write_database_id(app, name, new_id) unless @ephemeral
          end
        end
      end
    end

    def sync_database_id(app, name, id, _dir)
      toml = Toml.new(File.read(File.join(@root, @config.apps.fetch(app).fetch("repo"), "wrangler.toml")))
      section = toml.entries("env.#{@env}.d1_databases", array: true, where: ["database_name", name]).first
      return add("d1", :manual, name, "no [[env.#{@env}.d1_databases]] with database_name = \"#{name}\" in #{app}/wrangler.toml") unless section

      if toml.value(section, "database_id") == id
        add("d1", :ok, name)
      else
        add("d1", :sync, name, %(set database_id = "#{id}" in the entry database_name = "#{name}" of [[env.#{@env}.d1_databases]] in #{app}/wrangler.toml)) do
          write_database_id(app, name, id)
        end
      end
    end

    def write_database_id(app, name, id)
      path = File.join(@root, @config.apps.fetch(app).fetch("repo"), "wrangler.toml")
      toml = Toml.new(File.read(path))
      section = toml.entries("env.#{@env}.d1_databases", array: true, where: ["database_name", name]).first or raise "no d1 entry for #{name} in #{path}"
      toml.set(section, "database_id", id)
      File.write(path, toml.to_s)
    end

    def rulesets
      return add("ruleset", :manual, "GitHub rulesets", "gh is not usable") unless @github

      return unless @env == @config.env_names.first # the repositories are the same in every environment: once

      scoped_apps.each do |app|
        settings = @config.apps.fetch(app)
        check = settings["required_check"]
        dev_branch = settings["dev_branch"]
        next unless check || dev_branch

        repo = "#{@config.org}/#{settings.fetch('repo')}"
        # name, the check it requires, the branch it is about
        wanted = []
        # `dev` is the default branch of a repository that releases through it, so the rules about production name `main` itself.
        main = dev_branch ? "refs/heads/main" : "~DEFAULT_BRANCH"
        wanted << ["main requires #{check}", check, main] if check
        if dev_branch
          wanted << ["dev requires #{check}", check, "refs/heads/dev"] if check
          wanted << ["main requires #{STAGING_CHECK}", STAGING_CHECK, main]
        end
        say("GitHub: rulesets of #{repo}")
        begin
          details = dev_branch ? @github.ruleset_details(repo) : @github.ruleset_names(repo).to_h { |name| [name, nil] }
          present = details.keys
          branches = dev_branch ? { "dev" => "main", "staging" => "dev" }.map { |branch, from| [branch, from, @github.branch_exists?(repo, branch)] } : []
          default = dev_branch && @github.default_branch(repo)
        rescue GitHub::Error => e
          add("ruleset", :manual, repo, e.message)
          next
        end
        branches.each { |branch, from, there| branch_item(repo, branch, from, there) }
        wanted.each do |name, required, ref|
          if present.include?(name)
            current = details[name]
            if current && current[:include] != [ref]
              add("ruleset", :sync, "#{repo}: #{name}", "is about #{current[:include].join(', ')}, must be about #{ref}") do
                @github.update_ruleset(repo, current[:id], name, required, ref: ref)
              end
            else
              add("ruleset", :ok, "#{repo}: #{name}")
            end
          else
            add("ruleset", :create, "#{repo}: #{name}", "admins may bypass",
                commands: ["gh api -X POST repos/#{repo}/rulesets --input - <<'JSON'\n#{JSON.pretty_generate(GitHub.ruleset(name, required, ref: ref))}\nJSON"]) do
              @github.create_required_check(repo, name, required, ref: ref)
            end
          end
        end
        default_branch_item(repo, default) if dev_branch
      end
    end

    # The default branch of a repository that releases through `dev` is `dev`: new pull requests go there. After the rulesets, which must name `main` first.
    def default_branch_item(repo, default)
      return add("default_branch", :ok, "#{repo}: dev") if default == "dev"

      add("default_branch", :sync, "#{repo}: dev", "is #{default}; pull requests go to the default branch",
          commands: ["gh api -X PATCH repos/#{repo} -f default_branch=dev"]) do
        @github.set_default_branch(repo, "dev")
      end
    end

    # The check that lets only a pull request from `staging` into `main` (the job of .github/workflows/from-staging.yml).
    STAGING_CHECK = "from-staging"

    # The branches `dev` and `staging` of a repository that releases through them: what is deployed to the environment of that name. `dev` is made from `main`
    # when missing, `staging` from `dev`.
    def branch_item(repo, branch, from, there)
      return add("branch", :ok, "#{repo}: #{branch}") if there

      add("branch", :create, "#{repo}: #{branch}", "made from #{from}",
          commands: ["gh api -X POST repos/#{repo}/git/refs -f ref=refs/heads/#{branch} -f sha=$(gh api repos/#{repo}/git/ref/heads/#{from} --jq .object.sha)"]) do
        @github.create_branch(repo, branch, from: from)
      end
    end

    # What the deploy workflows of the repositories need to reach Cloudflare: the same token and account as infra itself, set as Actions secrets
    # (once, not per environment). GitHub never gives a value back, so a name that is there counts as done; to change a value, delete the secret and apply again.
    REPO_SECRETS = %w[CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID DEPLOY_APP_ID DEPLOY_APP_PRIVATE_KEY].freeze

    def repo_secrets
      return add("repo_secret", :manual, "GitHub Actions secrets", "gh is not usable") unless @github

      return unless @env == @config.env_names.first

      repos = scoped_apps.select { |app| @config.name(app, :pages, @env) || @config.name(app, :worker, @env) }
                         .map { |app| "#{@config.org}/#{@config.apps.fetch(app).fetch('repo')}" }.uniq
      repos.each do |repo|
        say("GitHub: secrets of #{repo}")
        begin
          present = @github.secret_names(repo)
        rescue GitHub::Error => e
          add("repo_secret", :manual, repo, e.message)
          next
        end
        REPO_SECRETS.each do |name|
          title = "#{repo}: #{name}"
          next add("repo_secret", :ok, title) if present.include?(name)

          value = @credentials[name].to_s
          next add("repo_secret", :manual, title, "#{name} is not set here (#{name.start_with?("DEPLOY") ? "run bin/infra deploy-app" : "infra/.env"}): not copied") if value.empty?

          add("repo_secret", :create, title, "value of #{name} from infra/.env",
              commands: ["gh secret set #{name} -R #{repo}"]) { @github.set_secret(repo, name, value) }
        end
      end
    end

    # The CNAME records of the hosts, at DNSimple. A record that points to another Pages address (a project that has been renamed) is pointed to the
    # right one; one with any other target is not changed: it is listed for a person.
    def dns
      pages_apps.each do |app|
        host = @config.host(app, @env)
        next unless host

        record = host.delete_suffix(".#{@config.zone}")
        target = "#{@config.name(app, :pages, @env)}.pages.dev"
        line = "at DNSimple, zone #{@config.zone}: #{record}  CNAME  #{target}"
        next add("dns", :manual, "CNAME #{record}", "#{line} (DNSIMPLE_ACCOUNT_ID and DNSIMPLE_API_TOKEN are not set)") unless @dnsimple

        say("DNSimple: record #{record}")
        begin
          found = @dnsimple.cname_record(record)
          present = found&.fetch(:content)
          others = present ? [] : @dnsimple.others(record)
        rescue DNSimple::Error => e
          next add("dns", :manual, "CNAME #{record}", "#{e.message}; #{line}")
        end
        if present == target
          add("dns", :ok, "CNAME #{record}")
        elsif present&.end_with?(".pages.dev")
          add("dns", :sync, "CNAME #{record}", "points to #{present}, will point to #{target}",
              commands: [%(curl -X PATCH "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT_ID/zones/#{@config.zone}/records/#{found.fetch(:id)}" -H "Authorization: Bearer $DNSIMPLE_API_TOKEN" ) +
                         %(-H "Accept: application/json" -H "Content-Type: application/json" --data '{"content":"#{target}"}')]) do
            @dnsimple.update_cname(found.fetch(:id), target)
          end
        elsif present
          add("dns", :manual, "CNAME #{record}", "points to #{present}, should be #{target}: change it at DNSimple")
        elsif others.any?
          list = others.map { |o| "#{o[:type]} record (DNSimple id #{o[:id]}) #{o[:content][0, 70].inspect}" }.join("; ")
          add("dns", :manual, "CNAME #{record}", "#{list} on #{host}: a CNAME cannot exist next to it. If it is not needed, delete it at DNSimple " \
                                                 "(zone #{@config.zone}, Records), then run plan again")
        else
          add("dns", :create, "CNAME #{record}", "#{record}  CNAME  #{target}",
              commands: [%(curl -X POST "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT_ID/zones/#{@config.zone}/records" -H "Authorization: Bearer $DNSIMPLE_API_TOKEN" ) +
                         %(-H "Accept: application/json" -H "Content-Type: application/json" --data '{"name":"#{record}","type":"CNAME","content":"#{target}","ttl":3600}')]) do
            @dnsimple.create_cname(record, target)
          end
        end
      end
    end

    # The secrets of the Workers: which names are in the Worker (wrangler lists names, never values) against the names it needs. What is missing is
    # uploaded from .secrets/<env> next to its wrangler.toml; what is missing there too is left to a person, with the line to write.
    def secrets
      scoped_apps.each do |app|
        dir = @config.worker_dir(app, @root)
        worker = @config.name(app, :worker, @env)
        next unless dir && worker

        say "wrangler: secrets of #{worker}"
        target = @ephemeral ? ["--name", worker] : ["--env", @env]
        listed = @runner.run("npx", "wrangler", "secret", "list", "--format", "json", *target, chdir: dir)
        names = secret_names(listed)
        relative = "#{File.basename(@config.repo_dir(app, @root))}/#{dir.delete_prefix(@config.repo_dir(app, @root)).delete_prefix("/")}".delete_suffix("/")
        source = ".secrets/#{@config.base_env(@env)}"
        unless names
          if @ephemeral && listed.err.include?("not found")
            add("secret", :later, worker, "the Worker is made by the deploy of the pull request; apply runs again after it")
            next
          end
          if listed.err.include?("not found")
            # Secrets need a Worker to be put on: it is deployed once from here (the pushes to main do it from then on), then the secrets go in.
            add("worker", :create, worker, "deploys #{worker} once (npm install, then npm run deploy:#{@env} in #{relative}), so that it has a place for its secrets") do
              # The packages first (the workspaces of a repository are linked by `npm install`; it changes package-lock.json when they are new).
              installed = @runner.run("npm", "install", "--no-audit", "--no-fund", chdir: @config.repo_dir(app, @root))
              raise "npm install in #{File.basename(@config.repo_dir(app, @root))} failed:\n#{installed.err.strip.lines.first(12).join}" unless installed.ok

              deployed = @runner.run("npm", "run", "deploy:#{@env}", chdir: dir)
              unless deployed.ok
                reason = deployed.err.strip.empty? ? deployed.out : deployed.err
                raise "npm run deploy:#{@env} in #{relative} failed:\n#{reason.strip.lines.first(12).join}"
              end
            end
            names = []
          else
            add("secret", :manual, worker, "wrangler secret list failed (#{listed.err.strip.lines.first.to_s.strip})")
            next
          end
        end

        needed = @config.secrets(app, @env)
        missing = needed - names
        next add("secret", :ok, worker, "#{needed.size} secrets") if missing.empty?

        values = secret_values(File.join(dir, source))
        if ENV["INFRA_SECRETS_FROM_ENV"] # in a workflow the values are secrets of the repository, passed as variables
          missing.each { |key| values[key] ||= ENV[key] unless ENV[key].to_s.empty? }
        end
        # Plain random values are made fresh for a short-lived environment (it must not share the sessions of dev), and only when missing elsewhere.
        made = missing & @config.generated_secrets(app)
        made = made.reject { |key| values[key] } unless @ephemeral
        rest = missing - made
        have = rest.select { |key| values[key] }
        lack = rest - have
        unless made.empty?
          detail = @ephemeral ? "generates #{made.join(", ")} (random) and uploads them" : "generates #{made.join(", ")} (random), keeps them in #{relative}/#{source} and uploads them"
          add("secret", :create, worker, detail) do
            fresh = made.to_h { |key| [key, generated_value(key)] }
            unless @ephemeral
              File.open(File.join(dir, source), "a", 0o600) { |file| fresh.each { |key, value| file.puts("#{key}=#{value}") } }
            end
            put_secrets(dir, fresh, target)
          end
        end
        unless have.empty?
          add("secret", :create, worker, "uploads #{have.join(", ")} from #{relative}/#{source}") do
            put_secrets(dir, have.to_h { |key| [key, values[key]] }, target)
          end
        end
        next if lack.empty?

        add("secret", :manual, worker, "the secrets #{lack.join(", ")} are missing in the Worker and have no value in #{relative}/#{source}; " \
                                        "write them there, one per line (KEY=value), then run apply again")
      end
    end

    # The names in the answer of `wrangler secret list --format json`, or nil.
    def secret_names(result)
      return nil unless result.ok

      JSON.parse(result.out).map { |entry| entry.fetch("name") }
    rescue JSON::ParserError, KeyError, NoMethodError
      nil
    end

    # KEY=value lines of a secrets file, quotes around the value removed; keys with no value are left out.
    def secret_values(path)
      return {} unless File.file?(path)

      # KEY=value per line; the lines that follow one that holds no `=` key belong to its value (a private key spans several lines).
      blocks = []
      File.readlines(path, chomp: true).each do |line|
        if line.match?(/\A\s*[A-Za-z_][A-Za-z0-9_]*=/)
          key, value = line.strip.split("=", 2)
          blocks << [key, [value.to_s]]
        elsif blocks.any? && !line.strip.empty? && !line.start_with?("#")
          blocks.last[1] << line
        end
      end
      blocks.filter_map do |key, parts|
        value = parts.join("\n").strip.sub(/\A(["'])(.*)\1\z/m, '\2')
        [key, value] unless value.empty?
      end.to_h
    end

    # One call for all: the values go in through stdin (never on the command line, never into a message).
    # The value of a secret that infra makes: one per key and run, so that apps which share it (the two Workers of the editor have the same
    # SESSION_SECRET and UPLOAD_LINK_SECRET) get the same one; a value that another app has in its file already is taken (not for a short-lived environment).
    def generated_value(key)
      @lock.synchronize do
        @generated[key] ||= begin
          kept = @ephemeral ? nil : @config.app_names.filter_map do |other|
            next unless @config.generated_secrets(other).include?(key) && (dir = @config.worker_dir(other, @root))

            secret_values(File.join(dir, ".secrets", @env))[key]
          end.first
          kept || (key == JWT_KEY ? signing_key : SecureRandom.hex(32))
        end
      end
    end

    # The signing key of `id` (ES256, a JWK on one line), as id/scripts/generate-key.mjs makes it.
    JWT_KEY = "JWT_PRIVATE_KEY"

    def signing_key
      made = @runner.run("npm", "run", "--silent", "generate-key", chdir: @config.repo_dir("id", @root))
      raise "npm run generate-key in id failed: #{made.err.strip.lines.first}" unless made.ok

      made.out.strip
    end

    def put_secrets(dir, values, target = ["--env", @env])
      result = @runner.run("npx", "wrangler", "secret", "bulk", *target, chdir: dir, stdin: JSON.generate(values))
      return if result.ok

      message = result.err.strip.lines.first.to_s.strip
      values.each_value { |value| message = message.gsub(value, "***") }
      raise "wrangler secret bulk failed: #{message}"
    end

    # The data repository: of a short-lived environment a clone of the one of dev, else a repository of its own, which the secrets of the organization
    # must reach (its workflow is written by sync-templates of the editor, data-repos.yaml).
    def data_repo
      return data_repo_clone if @ephemeral
      return add("data", :manual, @config.data_repo_slug(@env), "gh is not usable") unless @github

      slug = @config.data_repo_slug(@env)
      say "GitHub: repository #{slug}"
      there = @github.repo_exists?(slug)
      if there
        add("data", :ok, slug)
      else
        add("data", :create, slug, "a public repository for the data of #{@env}") { @github.create_repo(slug, "Daten der Umgebung #{@env}") }
      end
      @config.data_repo_secrets.each do |name|
        title = "#{slug}: #{name}"
        repos = @github.org_secret_repos(@config.org, name)
        next add("data", :ok, title) if repos.nil? || repos.include?(@config.data_repo(@env))

        add("data", :create, title, "may use the secret of the organization") { @github.allow_org_secret(@config.org, name, @github.repo_id(slug)) }
      end
    rescue GitHub::Error => e
      add("data", :manual, @config.data_repo_slug(@env), e.message.lines.first.to_s.strip)
    end

    # The data repository of a short-lived environment: a clone of the one of dev, in the sandbox organization (GitHub makes it in the background).
    def data_repo_clone
      return add("data", :manual, @config.data_repo_slug(@env), "gh is not usable") unless @github

      slug = @config.data_repo_slug(@env)
      source = @config.data_repo_source
      say "GitHub: repository #{slug}"
      return add("data", :ok, slug) if @github.repo_exists?(slug)

      add("data", :create, slug, "a copy of the main branch of #{source}", ready: -> { @github.repo_exists?(slug) ? nil : "GitHub has not finished the clone #{slug}" }) do
        @github.clone(source, *slug.split("/"))
      end
    rescue GitHub::Error => e
      add("data", :manual, @config.data_repo_slug(@env), e.message.lines.first.to_s.strip)
    end

    # The domain the sign-in mails are sent from, at Brevo, and the DNS records Brevo wants for it (at DNSimple). The domain belongs to all
    # environments, so it is looked at once, with the first.
    def mail_domain
      return unless @env == @config.env_names.first

      domain = @config.mail_domain
      return add("mail", :manual, domain, "BREVO_INFRA_API_KEY is not set in infra/.env (a key with the resource Account: read/write): add and authenticate the domain by hand at Brevo") unless @brevo
      return add("mail", :manual, domain, "DNSIMPLE_ACCOUNT_ID and DNSIMPLE_API_TOKEN are not set: the DNS records of the mail domain cannot be looked at") unless @dnsimple

      say "Brevo: domain #{domain}"
      info = @brevo.domain(domain)
      unless info
        records = []
        return add("mail", :create, domain, "adds the domain at Brevo and the DNS records Brevo names for it at DNSimple, then waits until Brevo authenticates it",
                   ready: -> { mail_ready(domain, records) }) do
          records.concat(Brevo.records(@brevo.create_domain(domain)))
          records.each { |record| make_mail_record(record) }
        end
      end

      records = Brevo.records(info)
      records.each { |record| mail_record(record) }
      if info["authenticated"]
        add("mail", :ok, domain, "authenticated at Brevo")
      else
        add("mail", :wait, domain, "waits until the DNS records are public and Brevo authenticates the domain", ready: -> { mail_ready(domain, records) })
      end
    rescue Brevo::Error, DNSimple::Error => e
      add("mail", :manual, @config.mail_domain, e.message)
    end

    # nil when Brevo has authenticated the domain; else what is awaited. The public DNS is looked at first (what Brevo will see), then Brevo is asked.
    def mail_ready(domain, records)
      missing = records.reject { |r| @dns_visible.call("#{mail_name(r[:host])}.#{@config.zone}", r[:type], r[:value]) }
      return "not public yet at 1.1.1.1 and 8.8.8.8: #{missing.map { |r| "#{r[:type]} #{mail_name(r[:host])}" }.join(", ")}" unless missing.empty?

      @brevo.authenticate(domain)
      nil
    rescue Brevo::Error => e
      "Brevo has not authenticated the domain yet: #{e.message[/\)\s*(.*)\z/m, 1] || e.message}"
    end

    # One record Brevo wants: there, missing (made by apply), or in the way of something (left to a person).
    def mail_record(record)
      name = mail_name(record[:host])
      type = record[:type]
      title = "#{type} #{name}"
      line = "#{name}  #{type}  #{record[:value]}"
      present = @dnsimple.contents(name, type).map { |c| unquote(c) }
      return add("dns", :ok, title) if present.include?(unquote(record[:value]))
      return add("dns", :manual, title, "has another value (#{present.first[0, 60].inspect}), Brevo wants #{record[:value][0, 60].inspect}: change it at DNSimple") if type == "CNAME" && present.any?

      clash = mail_clash(name, type)
      return add("dns", :manual, title, "#{clash} on #{name}.#{@config.zone}: it cannot exist next to the #{type} record #{line[0, 90]}. Delete it at DNSimple if it is not needed") if clash

      add("dns", :create, title, line, commands: [%(curl -X POST "https://api.dnsimple.com/v2/$DNSIMPLE_ACCOUNT_ID/zones/#{@config.zone}/records" -H "Authorization: Bearer $DNSIMPLE_API_TOKEN" ) +
                                                     %(-H "Accept: application/json" -H "Content-Type: application/json" --data '#{JSON.generate(name: name, type: type, content: record[:value], ttl: 3600)}')]) do
        @dnsimple.create_record(name, type, record[:value])
      end
    end

    def make_mail_record(record)
      name = mail_name(record[:host])
      return if @dnsimple.contents(name, record[:type]).map { |c| unquote(c) }.include?(unquote(record[:value]))

      @dnsimple.create_record(name, record[:type], record[:value])
    end

    # A CNAME cannot share its name with another record; another record cannot share its name with a CNAME.
    def mail_clash(name, type)
      if type == "CNAME"
        other = @dnsimple.others(name).first
        other && "#{other[:type]} record (DNSimple id #{other[:id]})"
      elsif @dnsimple.cname(name)
        "CNAME record"
      end
    end

    # The name at DNSimple of a host Brevo names: relative to the zone, whether Brevo gives it relative to the zone ("brevo1._domainkey.mail") or
    # to the mail domain ("@", "brevo1._domainkey").
    def mail_name(host)
      label = @config.mail_domain.delete_suffix(".#{@config.zone}")
      return label if host == "@"

      host == label || host.end_with?(".#{label}") ? host : "#{host}.#{label}"
    end

    def unquote(text) = text.to_s.strip.delete_prefix('"').delete_suffix('"').chomp(".")

    # The bucket, readable for everybody, and its CORS rules, made over the S3 API of Hetzner (safe to repeat). It needs the S3 keys of the environment, which only the Hetzner
    # console can make; the endpoint and the addresses that may upload come from the wrangler.toml of the editor Worker.
    def bucket
      name = @config.bucket(@env)
      worker = @config.worker_dir("editor", @root)
      secrets = File.join(worker, ".secrets", @env)
      keys = File.exist?(secrets) ? File.read(secrets).scan(/^(S3_ACCESS_KEY_ID|S3_SECRET_ACCESS_KEY)=(\S+)/).to_h : {}
      unless keys.size == 2
        return add("bucket", :manual, name, "at Hetzner (console): Object Storage bucket #{name} and S3 credentials of the project; put S3_ACCESS_KEY_ID and " \
                                              "S3_SECRET_ACCESS_KEY into editor/server/.secrets/#{@env} (and editor/api/.secrets/#{@env}), then run plan again")
      end

      toml = Toml.new(File.read(File.join(worker, "wrangler.toml")))
      env_vars = toml.entries("env.#{@env}.vars").first
      endpoint = env_vars && toml.value(env_vars, "S3_ENDPOINT")
      return add("bucket", :manual, name, "editor/server/wrangler.toml has no S3_ENDPOINT in [env.#{@env}.vars]") unless endpoint

      origins = bucket_origins(toml, env_vars)
      s3 = @s3.call(endpoint: endpoint, bucket: name, access_key_id: keys["S3_ACCESS_KEY_ID"], secret_access_key: keys["S3_SECRET_ACCESS_KEY"])
      say "Looking at the bucket #{name} …"
      status = s3.bucket_status
      unless [200, 404].include?(status)
        return add("bucket", :manual, name, "status #{status}: these keys cannot reach the bucket (wrong Hetzner project, or the name belongs to someone else)")
      end

      return add("bucket", :ok, name, "exists, public, with the CORS rules for #{origins.join(', ')}") if status == 200 && s3.public? && s3.cors_matches?(origins)

      verb = status == 200 ? "makes it public to read and sets its CORS rules" : "makes the bucket, public to read, and sets its CORS rules"
      add("bucket", :create, name, "#{verb} for #{origins.join(', ')} (safe to repeat)", commands: ["bin/infra apply --env #{@env}"]) do
        if status == 404 && !(200..299).cover?(s3.create_bucket)
          raise "bucket #{name} could not be made: make it in the Hetzner console"
        end
        code = s3.publish
        raise "#{name} could not be made public (status #{code})" unless (200..299).cover?(code)

        code, = s3.put_cors(origins)
        raise "the CORS rules of #{name} were refused (status #{code})" unless (200..299).cover?(code)
      end
    end

    # What the nightly backup (.github/workflows/backup.yml of infra) needs: its bucket at Scaleway, the secrets of the repository (Scaleway, Cloudflare)
    # and of its environment `<env>` (the S3 keys of the photo bucket, from editor/server/.secrets/<env>).
    BACKUP_SECRETS = %w[SCW_ACCESS_KEY SCW_SECRET_KEY CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID].freeze
    BACKUP_ENV_SECRETS = %w[S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY].freeze

    def backup
      return unless @config.watched_env_names.include?(@env)

      name = @config.backup_bucket(@env)
      keys = @credentials.slice("SCW_ACCESS_KEY", "SCW_SECRET_KEY").reject { |_, value| value.to_s.empty? }
      unless keys.size == 2
        return add("backup", :manual, name, "at Scaleway (console.scaleway.com): an account and an API key without expiry for Object Storage of its default " \
                                              "project; put SCW_ACCESS_KEY and SCW_SECRET_KEY into infra/.env, then run apply again")
      end

      settings = @config.backup
      s3 = @s3.call(endpoint: settings.fetch("endpoint"), region: settings.fetch("region"), bucket: name, access_key_id: keys["SCW_ACCESS_KEY"],
                    secret_access_key: keys["SCW_SECRET_KEY"])
      say "Looking at the bucket #{name} at Scaleway …"
      case (status = s3.bucket_status)
      when 200 then add("backup", :ok, name, "the bucket at Scaleway exists")
      when 404
        add("backup", :create, name, "makes the bucket at Scaleway (#{settings.fetch('region')})", commands: ["bin/infra apply --env #{@env}"]) do
          code = s3.create_bucket
          raise "bucket #{name} could not be made at Scaleway (status #{code})" unless (200..299).cover?(code)
        end
      else
        return add("backup", :manual, name, "status #{status}: these Scaleway keys cannot reach the bucket (another project, or the name belongs to someone else)")
      end
      backup_secrets
    end

    def backup_secrets
      return add("backup", :manual, "GitHub Actions secrets of the backup", "gh is not usable") unless @github

      repo = @config.infra_repo
      if @env == @config.env_names.first
        say("GitHub: secrets of #{repo}")
        present = @github.secret_names(repo)
        BACKUP_SECRETS.each do |name|
          title = "#{repo}: #{name}"
          next add("backup", :ok, title) if present.include?(name)

          value = @credentials[name].to_s
          next add("backup", :manual, title, "#{name} is not set in infra/.env: not copied") if value.empty?

          add("backup", :create, title, "value of #{name} from infra/.env", commands: ["gh secret set #{name} -R #{repo}"]) { @github.set_secret(repo, name, value) }
        end
      end

      file = File.join(@config.worker_dir("editor", @root), ".secrets", @env)
      values = File.exist?(file) ? File.read(file).scan(/^(S3_ACCESS_KEY_ID|S3_SECRET_ACCESS_KEY)=(\S+)/).to_h : {}
      say("GitHub: secrets of the environment #{@env} of #{repo}")
      there = @github.environment?(repo, @env)
      present = there ? @github.secret_names(repo, env: @env) : []
      BACKUP_ENV_SECRETS.each do |name|
        title = "#{repo} (#{@env}): #{name}"
        next add("backup", :ok, title) if present.include?(name)
        next add("backup", :manual, title, "#{name} is not in editor/server/.secrets/#{@env}: not copied") unless values[name]

        add("backup", :create, title, "value of #{name} from editor/server/.secrets/#{@env}", commands: ["gh secret set #{name} -R #{repo} --env #{@env}"]) do
          @github.create_environment(repo, @env)
          @github.set_secret(repo, name, values[name], env: @env)
        end
      end
    end

    # The end-to-end tests (e2e/ of infra, run by .github/workflows/e2e.yml against `test`) need some values as Actions secrets of infra, in its
    # environment `test`: the password of the test sign-in of `id` (TEST_LOGIN_PASSWORD) and the secret of the upload links (UPLOAD_LINK_SECRET of `api`),
    # from the secrets files of the Workers; and in the repository the deploy app, which sets the data back and closes the suggestions the tests send.
    # Only `test` has the test sign-in; apply makes it with the secrets of the Workers, and copies it on the next run.
    E2E_SECRET = "TEST_LOGIN_PASSWORD"
    E2E_WORKER_SECRETS = { "TEST_LOGIN_PASSWORD" => "id", "UPLOAD_LINK_SECRET" => "api" }.freeze
    E2E_CREDENTIALS = %w[DEPLOY_APP_ID DEPLOY_APP_PRIVATE_KEY].freeze

    def e2e_secrets
      return unless !@ephemeral && @config.secrets("id", @env).include?(E2E_SECRET)
      return add("e2e", :manual, "GitHub Actions secrets of the end-to-end tests", "gh is not usable") unless @github

      repo = @config.infra_repo
      say("GitHub: secrets of the environment #{@env} of #{repo}")
      present = @github.environment?(repo, @env) ? @github.secret_names(repo, env: @env) : []
      E2E_WORKER_SECRETS.each do |name, app|
        title = "#{repo} (#{@env}): #{name}"
        next add("e2e", :ok, title) if present.include?(name)

        dir = @config.worker_dir(app, @root)
        file = File.join(dir, ".secrets", @env)
        value = File.exist?(file) ? File.read(file)[/^#{name}=(\S+)/, 1] : nil
        where = "#{Pathname(dir).relative_path_from(Pathname(File.expand_path(@root)))}/.secrets/#{@env}"
        # Made by the secrets of the Workers on this run: the next apply copies it.
        next add("e2e", :manual, title, "#{name} is not in #{where} yet: apply again") unless value

        add("e2e", :create, title, "value of #{name} from #{where}", commands: ["gh secret set #{name} -R #{repo} --env #{@env}"]) do
          @github.create_environment(repo, @env)
          @github.set_secret(repo, name, value, env: @env)
        end
      end
      present = @github.secret_names(repo)
      E2E_CREDENTIALS.each do |name|
        title = "#{repo}: #{name}"
        next add("e2e", :ok, title) if present.include?(name)
        next add("e2e", :manual, title, "#{name} is not set here (run bin/infra deploy-app): not copied") if @credentials[name].to_s.empty?

        add("e2e", :create, title, "value of #{name} from infra/.secrets", commands: ["gh secret set #{name} -R #{repo}"]) { @github.set_secret(repo, name, @credentials[name]) }
      end
    rescue GitHub::Error => e
      add("e2e", :manual, "GitHub Actions secrets of the end-to-end tests", e.message)
    end

    # Web Analytics of the sites that count their page views, production only (no cookies, nothing kept in the browser): the token of the app's
    # site at Cloudflare (infra.yaml `analytics`) in the repository variable WEB_ANALYTICS_TOKEN. Cloudflare refuses its API for these sites to
    # our tokens, so a person makes the site in the dashboard and writes its token into infra.yaml.
    ANALYTICS_VARIABLE = "WEB_ANALYTICS_TOKEN"

    def analytics
      return unless @env == "production"

      apps = scoped_apps & @config.analytics_apps
      return if apps.empty?
      return add("analytics", :manual, "Web Analytics", "gh is not usable") unless @github

      say "GitHub: variables of the sites that count their page views"
      apps.each do |app|
        repo = "#{@config.org}/#{@config.apps.fetch(app).fetch('repo')}"
        title = "#{repo}: #{ANALYTICS_VARIABLE}"
        token = @config.analytics_token(app)
        unless token
          next add("analytics", :manual, title, "make a site for #{@config.analytics_hosts(app, @env).first} at dash.cloudflare.com › Web Analytics › Add a site " \
                                                "(JS snippet) and write its token (data-cf-beacon) into infra.yaml as `analytics` of #{app}, then run apply again")
        end
        next add("analytics", :ok, title) if @github.variables(repo)[ANALYTICS_VARIABLE] == token

        add("analytics", :sync, title, "sets it to the token of infra.yaml; the next build of #{app} counts its page views",
            commands: ["gh variable set #{ANALYTICS_VARIABLE} -R #{repo}"]) { @github.set_variable(repo, ANALYTICS_VARIABLE, token) }
      rescue GitHub::Error => e
        add("analytics", :manual, title, e.message)
      end
    end

    # The addresses that upload to the bucket: the editor and the photo sites of the environment. Dev shares its bucket with the local editor, so it
    # lists the addresses of the top-level [vars] too.
    def bucket_origins(toml, env_vars)
      sections = [env_vars]
      sections.concat(toml.entries("vars")) if @env == "dev"
      list = sections.flat_map do |section|
        [toml.value(section, "APP_URL"), *toml.value(section, "PHOTOS_ORIGINS").to_s.split(",")]
      end
      list.map(&:to_s).map(&:strip).reject(&:empty?).map { |url| URI(url).then { |u| "#{u.scheme}://#{u.host}#{u.port == u.default_port ? '' : ":#{u.port}"}" } }.uniq
    end

    APP_PERMISSIONS = { "contents" => "write", "pull_requests" => "write", "issues" => "read", "checks" => "read", "metadata" => "read" }.freeze
    APP_EVENTS = %w[pull_request push issue_comment pull_request_review_comment check_run check_suite].freeze
    LEVELS = %w[read write admin].freeze

    # The GitHub App of the editor cannot be made without a click in the browser (and a receiver for the manifest flow). What can be read is whether it
    # is installed with the permissions and events the editor needs; its callback and webhook address cannot (GitHub gives them only to the app itself).
    def github_app
      slug = @config.github_app(@env)
      say "GitHub: installation of the app #{slug}"
      installation = @github ? @github.installation(@config.org, slug) : :unknown
      return app_to_do("the installations of the organization could not be read (gh is needed)") if installation == :unknown
      return app_to_do("the app #{slug} is not installed in #{@config.org}") unless installation

      lacking = APP_PERMISSIONS.filter_map do |name, level|
        have = installation.fetch("permissions", {})[name]
        "#{name.tr('_', ' ')}: #{level}" if have.nil? || LEVELS.index(have).to_i < LEVELS.index(level)
      end
      lacking += (APP_EVENTS - installation.fetch("events", [])).map { |event| "event #{event}" }
      return app_to_do("lacking: #{lacking.join(', ')}") unless lacking.empty?

      add("app", :ok, "GitHub App #{slug}", "installed, permissions and events as needed (the callback address cannot be read: check it once)")
    rescue GitHub::Error => e
      app_to_do(e.message.lines.first.to_s.strip)
    end

    # The other GitHub Apps of the organization on the repositories infra.yaml names. Which repositories an installation has can only be read with a
    # GitHub App user token, so when `gh` cannot tell, apply adds all of them (the same call again changes nothing).
    def github_apps
      return unless @github && @env == @config.env_names.first # the installations are the same in every environment: once

      @config.github_apps.each do |slug, repos|
        say "GitHub: installation of the app #{slug}"
        installation = @github.installation(@config.org, slug)
        title = "GitHub App #{slug}"
        unless installation
          add("app", :manual, title, "not installed in #{@config.org}: open https://github.com/apps/#{slug}, install it on #{repos.join(', ')}")
          next
        end
        next add("app", :ok, title, "installed on all repositories (nothing to maintain)") if installation["repository_selection"] == "all"

        have = @github.installation_repos(installation.fetch("id"))
        missing = have ? repos - have : repos
        next add("app", :ok, title, "installed on #{repos.join(', ')}") if missing.empty?

        detail = have ? "adds #{missing.join(', ')}" : "adds #{missing.join(', ')} (cannot tell which are there already; adding again changes nothing)"
        add("app", :create, title, detail) { add_installation_repos(installation.fetch("id"), missing) }
      rescue GitHub::Error => e
        add("app", :manual, "GitHub App #{slug}", e.message.lines.first.to_s.strip)
      end
    end

    def add_installation_repos(id, repos)
      repos.each do |repo|
        @github.add_repo(id, @github.repo_id("#{@config.org}/#{repo}"))
      rescue GitHub::Error => e
        raise GitHub::Error, "#{e.message}\nAdd #{repo} by hand, or better set the app to All repositories once: https://github.com/organizations/#{@config.org}/settings/installations/#{id}"
      end
    end

    # Where the webhook of the editor's app points: the editor's Worker, behind the editor's address. Only where the editor has an address (production);
    # in dev it is a tunnel that changes. The app is asked as itself (its private key and the webhook secret are each in the secrets file of the Worker that has it).
    # A variable of [env.<env>.vars] in the wrangler.toml of the app's Worker, or nil.
    def worker_var(app, key)
      toml = Toml.new(File.read(File.join(@config.worker_dir(app, @root), "wrangler.toml")))
      vars = toml.entries("env.#{@env}.vars").first
      vars && toml.value(vars, key)
    end

    # The app whose Worker has the secret, and the file its value is in.
    def secret_owner(secret)
      owner = @config.app_names.find { |name| @config.secrets(name, @env).include?(secret) }
      owner && [owner, File.join(@config.worker_dir(owner, @root), ".secrets", @env)]
    end

    def github_app_webhook
      return unless @env == "production"

      base = @config.url("editor", @env) or return
      slug = @config.github_app(@env)
      expected = "#{base}/api/hook/github"
      title = "webhook of #{slug}"
      owner, key_file = secret_owner("GITHUB_APP_PRIVATE_KEY")
      _, file = secret_owner("WEBHOOK_SECRET")
      key = key_file && secret_values(key_file)["GITHUB_APP_PRIVATE_KEY"]
      secret = file && secret_values(file)["WEBHOOK_SECRET"]
      unless key && secret
        return add("webhook", :manual, title, "GITHUB_APP_PRIVATE_KEY (#{key_file}) and WEBHOOK_SECRET (#{file}) are needed (then apply sets the webhook to #{expected})")
      end

      client_id = owner && worker_var(owner, "GITHUB_CLIENT_ID")
      unless client_id
        return add("webhook", :manual, title, "GITHUB_CLIENT_ID is missing in [env.#{@env}.vars] of the wrangler.toml of the Worker")
      end

      say "GitHub: webhook of the app #{slug}"
      app = @github_app.call(slug, client_id, key)
      return add("webhook", :ok, title, expected) if app.hook_url == expected

      add("webhook", :create, title, "points to #{expected} (with the secret WEBHOOK_SECRET of #{file})",
          commands: ["open https://github.com/organizations/#{@config.org}/settings/apps/#{slug}"]) do
        app.set_hook(expected, secret)
      end
    rescue GitHubApp::Error => e
      add("webhook", :manual, title, e.message.lines.first.to_s.strip)
    end

    def app_to_do(reason)
      slug = @config.github_app(@env)
      base = @config.url("editor", @env) || "http://localhost:5174"
      hook = @config.url("editor", @env) && @env != "dev" ? "#{base}/api/hook/github" : "a tunnel to the Worker of the editor (smee.io, port 8788), path /hook/github"
      detail = <<~TEXT.chomp
        #{reason}
        Not made yet: run bin/infra editor-app --env #{@env} (one click at GitHub), then install it on #{@config.data_repo(@env)}. Else:
        Open https://github.com/apps/#{slug} (settings of the app in #{@config.org}) and set:

          Callback URL   #{base}/api/auth/callback
          Webhook URL    #{hook}
          Permissions    Contents: read & write
                         Pull requests: read & write
                         Issues: read
                         Checks: read
                         Metadata: read
          Events         Pull request, Push, Issue comment, Pull request review comment,
                         Check run, Check suite

        Details: editor/doc/einrichtung.md
      TEXT
      add("app", :manual, "GitHub App of the editor (#{@env})", detail)
    end
  end
end
