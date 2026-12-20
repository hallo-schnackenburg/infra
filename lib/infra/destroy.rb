# frozen_string_literal: true

require "json"

module Infra
  # Takes a short-lived environment (pr-<number>, local-<name>) down: its Workers, D1 databases and the clone of the data repository. It refuses
  # every other environment, and every name it would delete has to end in the environment's name. Only looks unless the actions are run.
  class Destroy
    class Refused < StandardError; end

    Item = Struct.new(:kind, :title, :action, keyword_init: true)

    attr_reader :items

    def initialize(config, root, env, cloudflare:, github:, runner: Runner.new, only: nil, progress: ->(_message) {})
      raise Refused, "#{env} is not a short-lived environment (pr-<number> or local-<name>): nothing is deleted there" unless config.ephemeral?(env)

      @config = config
      @root = root
      @env = env
      @cloudflare = cloudflare
      @github = github
      @runner = runner
      @only = only
      @progress = progress
      @items = []
    end

    # What exists of the environment, workers first (they use the databases).
    def build
      @items = []
      apps = @only ? @config.app_names & @only : @config.app_names
      scripts = @cloudflare ? @cloudflare.worker_scripts : []
      apps.each do |app|
        name = @config.name(app, :worker, @env)
        next unless name && scripts.include?(name)

        @items << Item.new(kind: "worker", title: guard(name), action: -> { @cloudflare.delete_worker(name) })
      end
      apps.each { |app| database(app) }
      repository if @github && (@only.nil? || @only.include?(@config.data_repo_app))
      self
    end

    def run(before: ->(_item) {})
      @items.each do |item|
        before.call(item)
        item.action.call
      end
    end

    private

    def database(app)
      name = @config.name(app, :d1, @env)
      return unless name

      @progress.call("wrangler: D1 databases (#{app})")
      listed = @runner.run("npx", "wrangler", "d1", "list", "--json", chdir: @config.repo_dir(app, @root))
      raise "wrangler d1 list failed: #{listed.err.strip.lines.first}" unless listed.ok
      return unless JSON.parse(listed.out).any? { |db| (db["name"] || db["database_name"]) == name }

      guard(name)
      @items << Item.new(kind: "d1", title: name, action: lambda {
        result = @runner.run("npx", "wrangler", "d1", "delete", name, "-y", chdir: @config.repo_dir(app, @root))
        raise "wrangler d1 delete #{name} failed: #{result.err.strip.lines.first}" unless result.ok
      })
    end

    def repository
      slug = @config.data_repo_slug(@env)
      guard(slug.split("/").last)
      return unless @github.repo_exists?(slug)

      @items << Item.new(kind: "data", title: slug, action: -> { @github.delete_repo(slug) })
    end

    # A name that does not end in the environment's name is never deleted.
    def guard(name)
      raise Refused, "#{name} does not end in -#{@env}: not deleted" unless name.end_with?("-#{@env}")

      name
    end
  end

  # Finds the short-lived environments whose pull request is closed (or gone): resources that belong to pr-<n> where pr-<n> is no longer open in the
  # repository of the app they belong to. Never touches local-<name>. What it finds is taken down by Destroy, per app.
  class Prune
    def initialize(config, root, cloudflare:, github:, runner: Runner.new)
      @config = config
      @root = root
      @cloudflare = cloudflare
      @github = github
      @runner = runner
    end

    # [[env, app], ...] sorted: the app whose part of the environment is left over.
    def stale
      open = Hash.new { |cache, app| cache[app] = @github.open_pull_requests("#{@config.org}/#{@config.apps.fetch(app).fetch('repo')}") }
      found(open)
    end

    private

    def found(open)
      pairs = []
      scripts = @cloudflare.worker_scripts
      @config.app_names.each do |app|
        names = scripts.grep(pattern(@config.apps.fetch(app)["worker"])) + databases(app)
        pairs.concat(names.filter_map { |name| (m = pattern(@config.apps.fetch(app)["worker"]).match(name)) ? [m[1], app] : database_env(app, name) })
      end
      pairs.concat(@github.repos_of_org(@config.sandbox_org).filter_map { |repo| (m = /\Adatabase-(pr-\d+)\z/.match(repo)) && [m[1], @config.data_repo_app] })
      pairs.uniq.reject { |env, app| open[app].include?(Integer(env.delete_prefix("pr-"))) }.sort
    end

    def databases(app)
      template = @config.apps.fetch(app)["d1"]
      return [] unless template

      listed = @runner.run("npx", "wrangler", "d1", "list", "--json", chdir: @config.repo_dir(app, @root))
      return [] unless listed.ok

      JSON.parse(listed.out).map { |db| db["name"] || db["database_name"] }.grep(pattern(template))
    end

    def database_env(app, name)
      match = pattern(@config.apps.fetch(app)["d1"]).match(name)
      match && [match[1], app]
    end

    # The names a template gives to pull requests: `schnackenburg-editor-worker-%{env}` -> schnackenburg-editor-worker-pr-12.
    def pattern(template)
      return /\A\z\A/ unless template

      prefix, suffix = template.split("%{env}", 2)
      /\A#{Regexp.escape(prefix)}(pr-\d+)#{Regexp.escape(suffix.to_s)}\z/
    end
  end
end
