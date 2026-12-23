# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/infra"

# A folder of repositories whose files carry exactly the names of infra.yaml (the real one), made for each test; a test changes one file.
module Fixture
  module_function

  def build(config, root)
    write(root, "editor/server/wrangler.toml", editor_server(config))
    write(root, "editor/api/wrangler.toml", api_worker(config))
    write(root, "id/wrangler.toml", id_worker(config))
    config.env_names.each do |env|
      write(root, "editor/app/wrangler.#{env}.toml", editor_pages(config, env))
      write(root, "id/pages/wrangler.#{env}.toml", pages_toml(config.name("id", :pages, env), config.name("id", :worker, env)))
      %w[calendar news photos].each do |app|
        write(root, "#{app}/wrangler.#{env}.toml", client_toml(config.name(app, :pages, env), config.name("api", :worker, env)))
      end
    end
    write(root, "editor/.github/workflows/schema.yml", "run: deploy --project-name #{config.name('schema', :pages, 'production')}\nrun: curl #{config.url('schema', 'production')}/\n")
    %w[calendar news photos website].each do |app|
      ids = 'export ID_BASE_URL=https://id.$domain'
      write(root, "#{app}/.github/workflows/build.yml", %(project="#{config.apps.fetch(app)['pages'].gsub('%{env}', '$env')}"\n#{ids}\n))
    end
  end

  def write(root, file, text)
    path = File.join(root, file)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def pages_toml(name, worker) = %(name = "#{name}"\n\n[[services]]\nbinding = "WORKER"\nservice = "#{worker}"\n)

  def editor_pages(config, env)
    %(name = "#{config.name('editor', :pages, env)}"\n\n[[services]]\nbinding = "EDITOR"\nservice = "#{config.name('editor', :worker, env)}"\n\n[[services]]\nbinding = "API"\nservice = "#{config.name('api', :worker, env)}"\n)
  end

  def client_toml(name, worker)
    %(name = "#{name}"\n\n[[env.production.services]]\nbinding = "API"\nservice = "#{worker}"\n\n[[env.preview.services]]\nbinding = "API"\nservice = "#{worker}"\n)
  end

  def editor_server(config)
    text = +%(name = "schnackenburg-editor-worker"\n\n[vars]\nALLOWED_ORIGIN = "#{config.local_url('editor')}"\nAPP_URL = "#{config.local_url('editor')}"\nPHOTOS_ORIGINS = "#{config.local_url('photos')}"\n)
    config.env_names.each do |env|
      text << %(\n[env.#{env}]\nworkers_dev = false\n\n[env.#{env}.vars]\n)
      text << %(GITHUB_CLIENT_ID = "Iv23licDc1FQiWBGaARJ"\nDATA_REPO = "#{config.data_repo_slug(env)}"\nS3_BUCKET = "#{config.bucket(env)}"\nS3_ENDPOINT = "https://nbg1.your-objectstorage.com"\n)
      text << %(APP_URL = "#{config.url('editor', env)}"\nALLOWED_ORIGIN = "#{config.url('editor', env)}"\n) if config.url("editor", env)
      text << %(PHOTOS_ORIGINS = "#{config.url('photos', env)}"\n)
    end
    text
  end

  def api_worker(config)
    text = +%(name = "schnackenburg-api-worker"\n\n[vars]\nALLOWED_ORIGIN = "#{config.local_url('editor')}"\nPHOTOS_ORIGINS = "#{config.local_url('photos')}"\nID_ISSUER = "#{config.local_url('id')}"\nSUGGEST_ORIGINS = "#{config.local_url('calendar')},#{config.local_url('news')}"\n)
    config.env_names.each do |env|
      text << %(\n[env.#{env}]\nworkers_dev = false\n\n[[env.#{env}.durable_objects.bindings]]\nname = "HUB"\nscript_name = "#{config.name('editor', :worker, env)}"\n\n[[env.#{env}.services]]\nbinding = "ID"\nservice = "#{config.name('id', :worker, env)}"\n\n[env.#{env}.vars]\n)
      text << %(GITHUB_CLIENT_ID = "Iv23licDc1FQiWBGaARJ"\nDATA_REPO = "#{config.data_repo_slug(env)}"\nS3_BUCKET = "#{config.bucket(env)}" # the bucket\nS3_ENDPOINT = "https://nbg1.your-objectstorage.com"\n)
      text << %(ALLOWED_ORIGIN = "#{config.url('editor', env)}"\n) if config.url("editor", env)
      text << %(ID_ISSUER = "#{config.url('id', env)}"\nPHOTOS_ORIGINS = "#{config.url('photos', env)}"\n)
      text << %(SUGGEST_ORIGINS = "#{config.url('calendar', env)},#{config.url('news', env)}"\n)
    end
    text
  end

  def id_worker(config)
    text = +%(name = "schnackenburg-id-worker"\n\n[vars]\nISSUER = "#{config.local_url('id')}"\nCOOKIE_DOMAIN = ".#{config.local_domain}"\nALLOWED_ORIGINS = "http://*.#{config.local_domain}"\nINVITE_RETURN = "#{config.local_url('photos')}/"\n)
    config.env_names.each do |env|
      text << %(\n[env.#{env}]\n\n[[env.#{env}.d1_databases]]\nbinding = "DB"\ndatabase_name = "#{config.name('id', :d1, env)}"\n\n)
      text << %([env.#{env}.vars]\nISSUER = "#{config.url('id', env)}"\nCOOKIE_DOMAIN = ".#{config.domain(env)}"\n)
    end
    text
  end
end
