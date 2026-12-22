# frozen_string_literal: true

module Infra
  # Makes the GitHub App of the editor for an environment (infra.yaml `github_app`) through the same manifest flow as DeployApp: one click at GitHub. What
  # GitHub gives back goes where the Workers read it: the client id into the wrangler files of both, the secrets into their .secrets/<env> (never printed).
  class EditorApp < DeployApp
    PERMISSIONS = { contents: "write", pull_requests: "write", issues: "read", checks: "read", metadata: "read" }.freeze

    def initialize(config, root, env, **options)
      super(org: config.org, secrets_dir: nil, **options)
      @config = config
      @root = root
      @env = env
    end

    private

    def name = @config.github_app(@env)

    def manifest(redirect)
      base = @config.url("editor", @env)
      {
        name: name, url: base, redirect_url: redirect, public: false, callback_urls: ["#{base}/api/auth/callback"],
        hook_attributes: { url: "#{base}/api/hook/github", active: true },
        default_permissions: PERMISSIONS, default_events: Plan::APP_EVENTS
      }
    end

    # The key on one line: a line of it that ends with "=" would be read as another secret (the Workers and secret_values know \n).
    def keep(app)
      { "editor" => { "GITHUB_CLIENT_SECRET" => app.fetch("client_secret"), "WEBHOOK_SECRET" => app.fetch("webhook_secret") },
        "api" => { "GITHUB_APP_PRIVATE_KEY" => app.fetch("pem").strip.gsub("\n") { "\\n" } } }.each do |owner, secrets|
        dir = @config.worker_dir(owner, @root)
        file = File.join(dir, ".secrets", @env)
        FileUtils.mkdir_p(File.dirname(file))
        File.open(file, "a", 0o600) { |out| secrets.each { |key, value| out.puts("#{key}=#{value}") } }
        path = File.join(dir, "wrangler.toml")
        toml = Toml.new(File.read(path))
        vars = toml.entries("env.#{@env}.vars").first or raise Error, "no [env.#{@env}.vars] in #{path}"
        toml.set(vars, "GITHUB_CLIENT_ID", app.fetch("client_id"))
        File.write(path, toml.to_s)
      end
    end
  end
end
