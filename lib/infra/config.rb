# frozen_string_literal: true

require "yaml"

module Infra
  # infra.yaml and the names that follow from it.
  class Config
    attr_reader :org, :zone, :apps, :environments

    def self.load(path = File.join(ROOT, "infra.yaml"))
      new(YAML.safe_load(File.read(path)))
    end

    def initialize(data)
      @data = data
      @org = data.fetch("org")
      @zone = data.fetch("zone")
      @environments = data.fetch("environments")
      @apps = data.fetch("apps")
    end

    # The short-lived environments: one per pull request (pr-12) and one per developer (local-sven).
    EPHEMERAL = /\A(?:pr-\d+|local-[a-z0-9][a-z0-9-]*)\z/

    def env_names = environments.keys

    # The environments people use: in the dashboard and in the backup (not `test`, whose data are made up).
    def watched_env_names = environments.reject { |_, settings| settings["watched"] == false }.keys

    def ephemeral?(env) = env.to_s.match?(EPHEMERAL)

    def valid_env?(env) = environments.key?(env) || ephemeral?(env)

    # The environment whose settings a short-lived one takes (the test data and the dev login belong to dev).
    def base_env(env) = ephemeral?(env) ? "dev" : env

    def sandbox_org = @data.fetch("sandbox_org")

    def data_repo_app = @data.fetch("data_repo_app")

    def app_names = apps.keys

    # The name of `kind` (worker, pages, d1) of an app in an environment, or nil if the app has none.
    def name(app, kind, env)
      template = apps.fetch(app)[kind.to_s]
      template && format(template, env: env)
    end

    # The folder of the Worker of an app (wrangler.toml, .secrets/<env>), or nil if the app has no secrets.
    def worker_dir(app, root)
      config = apps.fetch(app)
      config["secrets"] && File.expand_path(config.fetch("worker_dir", "."), repo_dir(app, root))
    end

    # The secrets of an app that are plain random values: infra makes them itself when they are missing.
    def generated_secrets(app)
      apps.fetch(app).fetch("generated_secrets", [])
    end

    # The names of the secrets the Worker of an app needs in an environment.
    def secrets(app, env)
      limits = apps.fetch(app).fetch("secrets_in", {})
      base = base_env(env)
      apps.fetch(app).fetch("secrets", []).select { |key| limits.fetch(key, [base]).include?(base) }
    end

    # `database-dev`, `hallo-schnackenburg/database-dev`
    def data_repo(env) = ephemeral?(env) ? "database-#{env}" : format(@data.fetch("data_repo"), env: env)

    # The one of a developer is in the organization itself: the GitHub App they sign in with is installed only there.
    def data_repo_slug(env) = "#{env.to_s.start_with?("pr-") ? sandbox_org : org}/#{data_repo(env)}"

    # The secrets of the organization a data repository needs.
    def data_repo_secrets = @data.fetch("data_repo_secrets", [])

    # What the clone of a short-lived environment is made from.
    def data_repo_source = data_repo_slug("dev")

    def bucket(env) = format(@data.fetch("bucket"), env: base_env(env))

    def bucket_endpoint = @data.fetch("bucket_endpoint")

    # The backup at Scaleway: bucket (with %{env}), endpoint, region, keep_days, keep_months.
    def backup = @data.fetch("backup")

    def backup_bucket(env) = format(backup.fetch("bucket"), env: env)

    # The repository of infra itself, where the backup runs.
    def infra_repo = "#{org}/infra"

    def mail_domain = @data.fetch("mail_domain")

    def github_app(env) = format(@data.fetch("github_app"), env: env)

    # The other GitHub Apps: slug => the repositories (names without the org) they must be installed on.
    def github_apps = @data.fetch("github_apps", {}).transform_values { |app| app.fetch("repos") }

    def domain(env) = environments.fetch(env).fetch("domain")

    # The host of an app in an environment, or nil (no host, or not in this environment).
    def host(app, env)
      config = apps.fetch(app)
      return nil unless config["host"]
      return nil if ephemeral?(env) # no own address: the ones Cloudflare gives
      return nil if config["hosts_in"] && !config["hosts_in"].include?(env)

      "#{config['host']}.#{domain(env)}"
    end

    # The apps that count their page views with Cloudflare Web Analytics (infra.yaml `analytics`, production only), the token of an app's site
    # there (nil while it is not written into infra.yaml), and the addresses its pages are served at.
    def analytics_apps = app_names.select { |app| apps.fetch(app).key?("analytics") }

    def analytics_token(app) = apps.fetch(app)["analytics"].to_s[/\A\h{32}\z/]

    def analytics_hosts(app, env) = [host(app, env), "#{name(app, :pages, env)}.pages.dev"].compact

    # The address of the site an app replaces (infra.yaml `replaces`), or nil.
    def replaces(app) = apps.fetch(app)["replaces"]

    def url(app, env)
      host = host(app, env)
      host && "https://#{host}"
    end

    def repo_dir(app, root) = File.join(root, apps.fetch(app).fetch("repo"))
  end
end
