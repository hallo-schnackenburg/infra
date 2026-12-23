# frozen_string_literal: true

require "fileutils"
require "socket"

module Infra
  # The environment of a developer on their own machine: the apps run locally, the data are a repository of their own (`database-local-<name>`, a copy
  # of the one of dev), so that nobody's work gets in the way of anybody else's. The pictures are read from the bucket of dev and put there, never deleted
  # (KEEP_FILES). Setting up is safe to repeat: what is there stays.
  class Local
    class Error < StandardError; end

    # name, folder, command, address. The sites are told the rest by `site_env`.
    SERVERS = [
      ["id", "id", %w[npm run local], 8790],
      ["server", "editor", %w[npm run local:server], 8788],
      ["api", "editor", %w[npm run local:api], 8789],
      ["editor", "editor", %w[npm run local], 5174],
      ["website", "website", %w[bin/serve], 4000],
      ["photos", "photos", %w[bin/serve], 4001],
      ["calendar", "calendar", %w[bin/serve], 4002],
      ["news", "news", %w[bin/serve], 4003]
    ].freeze
    # The files the Workers of the editor read locally.
    SECRETS = %w[editor/server/.secrets/local editor/api/.secrets/local].freeze

    def initialize(config, root, name, github:, runner: Runner.new, out: $stdout)
      @config = config
      @root = root
      @env = "local-#{name}"
      raise Error, "#{name} is no name for an environment (a-z, 0-9, -)" unless config.ephemeral?(@env)

      @github = github
      @runner = runner
      @out = out
    end

    def slug = @config.data_repo_slug(@env)

    # What the sites need to know: where the data and the pictures are, and the local sign-in.
    def site_env
      { "CONTENTS_DIR" => data_dir, "FILES_BASE_URL" => "https://#{@config.bucket(@env)}.#{@config.bucket_endpoint.delete_prefix('https://')}", "ID_BASE_URL" => "http://localhost:8790", "LANG" => ENV["LANG"] || "en_US.UTF-8" }
    end

    def data_dir = File.join(@root, "database", "local")

    def set_up
      repository
      checkout
      SECRETS.each { |file| settings(File.join(@root, file)) }
    end

    private

    # Its workflow is switched off before the data come: it would check them with the code of dev, not with the one that is worked on. Without the index
    # it makes, the Workers read the entries themselves.
    def repository
      return say("#{slug} is there") if @github.repo_exists?(slug)

      say "making #{slug}, a copy of #{@config.data_repo_source}"
      @github.clone(@config.data_repo_source, *slug.split("/"), public: true, before_push: lambda {
        gh("api", "-X", "PUT", "repos/#{slug}/actions/permissions", "-F", "enabled=false")
      })
      app_access
    end

    # The sign-in of the local editor is the GitHub App of dev. GitHub mostly lets only an owner add a repository to it in the browser: that is said, the rest goes on.
    def app_access
      app = @config.github_app("dev")
      installation = @github.installation(@config.org, app) or raise Error, "the GitHub App #{app} is not installed in #{@config.org}"
      return if installation["repository_selection"] == "all"

      begin
        @github.add_repo(installation.fetch("id"), @github.repo_id(slug))
      rescue GitHub::Error
        say "BY HAND: add #{slug.split('/').last} to the GitHub App #{app} (Repository access, Save):\n  https://github.com/organizations/#{@config.org}/settings/installations/#{installation.fetch('id')}"
      end
    end

    def checkout
      if File.directory?(File.join(data_dir, ".git"))
        origin = run("git", "-C", data_dir, "remote", "get-url", "origin").strip
        raise Error, "#{data_dir} belongs to #{origin}, not to #{slug}" unless origin.end_with?("#{slug}.git")

        return say("#{data_dir} is there")
      end
      run("git", "clone", "--quiet", "git@github.com:#{slug}.git", data_dir)
      say "data in #{data_dir}"
    end

    # Changes only the two lines that are about the data; the values of the others are not looked at.
    def settings(path)
      raise Error, "#{path} is missing (see .secrets/example next to it)" unless File.exist?(path)

      text = File.read(path)
      changed = { "DATA_REPO" => slug, "KEEP_FILES" => "on" }.reduce(text) do |all, (key, value)|
        line = "#{key}=#{value}"
        all.match?(/^#{key}=/) ? all.gsub(/^#{key}=.*$/, line) : "#{all.chomp}\n#{line}\n"
      end
      return if changed == text

      File.write(path, changed)
      say "#{path}: DATA_REPO, KEEP_FILES"
    end

    def gh(*args) = run("gh", *args)

    def run(*command)
      result = @runner.run(*command)
      raise Error, "#{command.first(3).join(' ')}: #{(result.err + result.out).strip}" unless result.ok

      result.out
    end

    def say(text) = @out.puts(text)
  end

  # Runs the servers of Local until Ctrl-C; every line of theirs has their name in front. One that ends does not stop the others.
  class LocalServers
    def initialize(root, env, servers: Local::SERVERS, out: $stdout)
      @root = root
      @env = env
      @servers = servers
      @out = out
    end

    # The servers whose port somebody listens on already: they were started another way, maybe with other data.
    def taken
      @servers.select do |_, _, _, port|
        %w[127.0.0.1 ::1].any? { |host| Socket.tcp(host, port, connect_timeout: 1) { true } rescue false }
      end
    end

    def run
      width = @servers.map { |name, *| name.size }.max
      children = @servers.map do |name, folder, command, _port|
        read, write = IO.pipe
        pid = Process.spawn(@env, *command, chdir: File.join(@root, folder), in: File::NULL, out: write, err: write, pgroup: true)
        write.close
        reader = Thread.new do
          read.each_line { |line| @out.puts("#{name.ljust(width)} | #{line.scrub}") }
          Process.wait(pid)
          @out.puts("#{name.ljust(width)} | ended (#{$?.exitstatus || 'stopped'})")
        end
        [pid, reader]
      end
      children.each { |_, reader| reader.join }
    rescue Interrupt
      @out.puts
    ensure
      stop(children || [])
    end

    private

    def stop(children)
      children.each do |pid, reader|
        Process.kill("INT", -pid) if reader.alive?
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
      children.each { |pid, reader| reader.join(5) || (Process.kill("KILL", -pid) rescue nil) }
    end
  end
end
