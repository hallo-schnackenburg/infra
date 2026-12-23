# frozen_string_literal: true

module Infra
  # What the files of the repositories must say, derived from infra.yaml: one Requirement for each value of a wrangler file, and one Text for each
  # name a workflow has to contain.
  #
  #   table     "" for the top of the file, else the table (`env.production.vars`)
  #   list      the table is an array of tables (`[[env.production.services]]`)
  #   where     [key, value]: only the entry with that value (the binding ID)
  #   optional  the table may be missing (nothing is demanded then)
  Requirement = Struct.new(:file, :table, :key, :value, :list, :where, :optional, keyword_init: true) do
    def line = %(#{key} = "#{value}")

    # What the table would look like, for one that is missing.
    def block
      pairs = [where, [key, value]].compact.uniq
      "#{list ? "[[#{table}]]" : "[#{table}]"}\n#{pairs.map { |k, v| %(#{k} = "#{v}") }.join("\n")}"
    end
  end

  Text = Struct.new(:file, :must_contain, :line, keyword_init: true)

  class Requirements
    def initialize(config)
      @config = config
      @all = []
    end

    def all
      @config.env_names.each do |env|
        editor_server(env)
        api_worker(env)
        id_worker(env)
        id_pages(env)
        editor_app(env)
        clients(env)
      end
      local
      client_workflows
      schema_workflow
      @all.uniq
    end

    private

    def req(file, table, key, value, list: false, where: nil, optional: false)
      return if value.nil?

      @all << Requirement.new(file: file, table: table, key: key, value: value, list: list, where: where, optional: optional)
    end

    # The top level of the wrangler files is local development.
    def local
      editor, photos, id = %w[editor photos id].map { |app| @config.local_url(app) }
      { "APP_URL" => editor, "ALLOWED_ORIGIN" => editor, "PHOTOS_ORIGINS" => photos }.each { |key, value| req("editor/server/wrangler.toml", "vars", key, value) }
      { "ALLOWED_ORIGIN" => editor, "PHOTOS_ORIGINS" => photos, "ID_ISSUER" => id, "SUGGEST_ORIGINS" => %w[calendar news].map { |app| @config.local_url(app) }.join(",") }
        .each { |key, value| req("editor/api/wrangler.toml", "vars", key, value) }
      { "ISSUER" => id, "COOKIE_DOMAIN" => ".#{@config.local_domain}", "ALLOWED_ORIGINS" => "http://*.#{@config.local_domain}", "INVITE_RETURN" => "#{photos}/" }
        .each { |key, value| req("id/wrangler.toml", "vars", key, value) }
    end

    # The `name` in a wrangler.toml is the name without the environment: wrangler appends -<env> to it.
    def base(app, kind) = @config.apps.fetch(app).fetch(kind.to_s).sub(/-%\{env\}\z/, "")

    # The Worker of the editor itself (editor/server) and the api Worker (editor/api) both carry the data repository and the bucket.
    def editor_server(env)
      file = "editor/server/wrangler.toml"
      vars = "env.#{env}.vars"
      req(file, "", "name", base("editor", :worker))
      req(file, vars, "DATA_REPO", @config.data_repo_slug(env))
      req(file, vars, "S3_BUCKET", @config.bucket(env))
      req(file, vars, "S3_ENDPOINT", @config.bucket_endpoint)
      if (url = @config.url("editor", env))
        req(file, vars, "APP_URL", url)
        req(file, vars, "ALLOWED_ORIGIN", url)
      end
      req(file, vars, "PHOTOS_ORIGINS", @config.url("photos", env))
    end

    def api_worker(env)
      file = "editor/api/wrangler.toml"
      vars = "env.#{env}.vars"
      req(file, "", "name", base("api", :worker))
      req(file, vars, "DATA_REPO", @config.data_repo_slug(env))
      req(file, vars, "S3_BUCKET", @config.bucket(env))
      req(file, vars, "S3_ENDPOINT", @config.bucket_endpoint)
      req(file, vars, "ALLOWED_ORIGIN", @config.url("editor", env)) if @config.url("editor", env)
      req(file, vars, "ID_ISSUER", @config.url("id", env))
      req(file, vars, "PHOTOS_ORIGINS", @config.url("photos", env))
      req(file, vars, "SUGGEST_ORIGINS", %w[calendar news].map { |app| @config.url(app, env) }.join(","))
      req(file, "env.#{env}.services", "service", @config.name("id", :worker, env), list: true, where: %w[binding ID])
      # The hub is a Durable Object of the editor's Worker.
      req(file, "env.#{env}.durable_objects.bindings", "script_name", @config.name("editor", :worker, env), list: true, where: %w[name HUB])
    end

    def id_worker(env)
      file = "id/wrangler.toml"
      req(file, "", "name", base("id", :worker))
      req(file, "env.#{env}.vars", "ISSUER", @config.url("id", env))
      req(file, "env.#{env}.vars", "COOKIE_DOMAIN", ".#{@config.domain(env)}")
      req(file, "env.#{env}.d1_databases", "database_name", @config.name("id", :d1, env), list: true)
    end

    def id_pages(env)
      file = "id/pages/wrangler.#{env}.toml"
      req(file, "", "name", @config.name("id", :pages, env))
      req(file, "services", "service", @config.name("id", :worker, env), list: true)
    end

    def clients(env)
      %w[calendar news photos].each do |app|
        file = "#{@config.apps.fetch(app)['repo']}/wrangler.#{env}.toml"
        req(file, "", "name", @config.name(app, :pages, env))
        %w[env.production.services env.preview.services].each do |table|
          req(file, table, "service", @config.name("api", :worker, env), list: true, optional: true)
        end
      end
    end

    def editor_app(env)
      file = "editor/app/wrangler.#{env}.toml"
      req(file, "", "name", @config.name("editor", :pages, env))
      req(file, "services", "service", @config.name("editor", :worker, env), list: true, where: %w[binding EDITOR])
      req(file, "services", "service", @config.name("api", :worker, env), list: true, where: %w[binding API])
    end

    # The page of the schema has one Pages project and one address.
    def schema_workflow
      file = "editor/.github/workflows/schema.yml"
      project = "--project-name #{@config.name('schema', :pages, 'production')}"
      url = @config.url("schema", "production")
      @all << Text.new(file: file, must_contain: project, line: project)
      @all << Text.new(file: file, must_contain: url, line: url)
    end

    # The Pages project and the address of the sign-in service are made of the environment in the build.
    def client_workflows
      %w[calendar news photos website].each do |app|
        file = "#{@config.apps.fetch(app)['repo']}/.github/workflows/build.yml"
        pattern = @config.apps.fetch(app).fetch("pages").gsub("%{env}", "$env")
        @all << Text.new(file: file, must_contain: pattern, line: %(project="#{pattern}"))
        next if app == "website"

        id = "https://#{@config.apps.fetch('id').fetch('host')}.$domain"
        @all << Text.new(file: file, must_contain: id, line: "export ID_BASE_URL=#{id}")
      end
    end
  end
end
