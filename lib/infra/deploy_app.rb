# frozen_string_literal: true

require "fileutils"
require "json"
require "net/http"
require "securerandom"
require "socket"
require "uri"

module Infra
  # Makes the GitHub App that the workflows deploy with (it makes and takes down the clones of the data repository, comments on pull requests), through
  # GitHub's manifest flow: this serves a page on localhost that sends the manifest to GitHub, GitHub asks a person to create the app (one click) and sends
  # the browser back here with a code, which is exchanged for the app's id and private key. Both are written to .secrets/ (never printed).
  class DeployApp
    class Error < StandardError; end

    NAME = "schnackenburg-deploy"
    FILES = { id: "deploy-app.id", key: "deploy-app.pem" }.freeze

    def self.manifest(org, redirect)
      {
        name: NAME, url: "https://github.com/#{org}/infra", redirect_url: redirect, public: true,
        default_permissions: { administration: "write", contents: "write", pull_requests: "write", metadata: "read" }, default_events: []
      }
    end

    # The id and the private key of the app, from .secrets/ (nil when it is not made yet).
    def self.credentials(secrets_dir)
      id = File.join(secrets_dir, FILES[:id])
      key = File.join(secrets_dir, FILES[:key])
      return {} unless File.file?(id) && File.file?(key)

      { "DEPLOY_APP_ID" => File.read(id).strip, "DEPLOY_APP_PRIVATE_KEY" => File.read(key) }
    end

    def initialize(org:, secrets_dir:, http: nil, out: $stderr, opener: nil)
      @org = org
      @dir = secrets_dir
      @http = http || method(:post)
      @out = out
      @opener = opener
      @state = SecureRandom.hex(16)
    end

    def run(port: 0)
      server = TCPServer.new("127.0.0.1", port)
      port = server.addr[1]
      redirect = "http://localhost:#{port}/callback"
      url = "http://localhost:#{port}/"
      @out.puts "Open #{url} and press \"Create GitHub App\" at GitHub (Ctrl-C stops)."
      @opener&.call(url)
      loop do
        client = server.accept
        done = serve(client, redirect)
        client.close
        return done if done
      end
    ensure
      server&.close
    end

    # One request. The page that sends the manifest is `/`; GitHub sends the person back to `/callback`.
    def serve(client, redirect)
      request = client.gets.to_s
      loop { break if client.gets.to_s.strip.empty? }
      path = request.split[1].to_s
      case URI(path).path
      when "/"
        respond(client, 200, form(redirect))
        nil
      when "/callback"
        query = URI.decode_www_form(URI(path).query.to_s).to_h
        raise Error, "the answer of GitHub does not belong to this request" unless query["state"] == @state

        app = convert(query.fetch("code"))
        respond(client, 200, page("The app #{app['slug']} is made.", install_links(app)))
        app
      else
        respond(client, 404, page("Not found", ""))
        nil
      end
    rescue Error, KeyError => e
      respond(client, 400, page("Failed", e.message))
      raise Error, e.message
    end

    # Exchanges the code for the app (id, private key, ...) and keeps id and key.
    def convert(code)
      status, body = @http.call("https://api.github.com/app-manifests/#{code}/conversions")
      raise Error, "GitHub did not give the app (#{status})" unless status == 201

      app = JSON.parse(body)
      keep(app)
      app
    end

    private

    def name = NAME

    def manifest(redirect) = self.class.manifest(@org, redirect)

    def keep(app)
      FileUtils.mkdir_p(@dir)
      write(FILES[:id], "#{app.fetch('id')}\n")
      write(FILES[:key], app.fetch("pem"))
    end

    def write(name, text)
      path = File.join(@dir, name)
      File.write(path, text, perm: 0o600)
      File.chmod(0o600, path)
    end

    def install_links(app)
      # The page of a public app that lists every account the person may install it on (the settings page of an organization exists only for its owner).
      ["https://github.com/apps/#{app['slug']}/installations/new"]
    end

    def form(redirect)
      manifest = JSON.generate(manifest(redirect)).gsub("&", "&amp;").gsub('"', "&quot;")
      <<~HTML
        <!doctype html><meta charset="utf-8"><title>#{name}</title>
        <form id="f" method="post" action="https://github.com/organizations/#{@org}/settings/apps/new?state=#{@state}">
          <input type="hidden" name="manifest" value="#{manifest}">
          <button>Create GitHub App</button>
        </form>
        <script>document.getElementById("f").submit()</script>
      HTML
    end

    def page(title, body)
      links = body.is_a?(Array) ? body.map { |link| %(<p><a href="#{link}">#{link}</a></p>) }.join : "<p>#{body}</p>"
      "<!doctype html><meta charset=\"utf-8\"><title>#{title}</title><h1>#{title}</h1>#{links}"
    end

    def respond(client, status, body)
      client.print "HTTP/1.1 #{status} OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
    end

    def post(url)
      uri = URI(url)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true) do |http|
        http.request(Net::HTTP::Post.new(uri, "Accept" => "application/vnd.github+json", "User-Agent" => "schnackenburg-infra"))
      end
      [response.code.to_i, response.body]
    end
  end
end
