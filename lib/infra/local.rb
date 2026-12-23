# frozen_string_literal: true

require "fileutils"
require "socket"
require "tmpdir"

module Infra
  # The environment of a developer on their own machine: the apps run locally, the data are a repository of their own (`database-local-<name>`, a copy
  # of the one of dev), so that nobody's work gets in the way of anybody else's. The pictures are read from the bucket of dev and put there, never deleted
  # (KEEP_FILES). Setting up is safe to repeat: what is there stays.
  class Local
    class Error < StandardError; end

    # name, folder, command, port, and what a server says when it is ready, if an open port is not enough. The sites are told the rest by `site_env`.
    SERVERS = [
      ["id", "id", %w[npm run local], 8790, /Ready on/],
      ["server", "editor", %w[npm run local:server], 8788, /Ready on/],
      ["api", "editor", %w[npm run local:api], 8789, /Ready on/],
      ["editor", "editor", %w[npm run local], 5174],
      ["website", "website", %w[bin/serve], 4000],
      ["photos", "photos", %w[bin/serve], 4001],
      ["calendar", "calendar", %w[bin/serve], 4002],
      ["news", "news", %w[bin/serve], 4003]
    ].freeze
    # The files the Workers of the editor read locally.
    SECRETS = %w[editor/server/.secrets/local editor/api/.secrets/local].freeze

    def initialize(config, root, name, github:, runner: Runner.new, out: $stdout, steps: Steps.new(out))
      @config = config
      @root = root
      @env = "local-#{name}"
      raise Error, "#{name} is no name for an environment (a-z, 0-9, -)" unless config.local?(@env)

      @github = github
      @runner = runner
      @steps = steps
    end

    def slug = @config.data_repo_slug(@env)

    # What the sites need to know: where the data and the pictures are, and the local sign-in. They do not pull the data: LocalPull does it for all.
    def site_env
      { "CONTENTS_DIR" => data_dir, "PULL_INTERVAL" => "0", "FILES_BASE_URL" => "https://#{@config.bucket(@env)}.#{@config.bucket_endpoint.delete_prefix('https://')}", "ID_BASE_URL" => @config.local_url("id"), "LANG" => ENV["LANG"] || "en_US.UTF-8" }
    end

    # The names of the apps: server => address; those that are not opened by anybody (server, api) have none.
    def urls = SERVERS.to_h { |name, *| [name, @config.local_url(name)] }.compact

    # The same for the proxy: host => port.
    def hosts = SERVERS.to_h { |name, _, _, port| [@config.local_host(name), port] }.reject { |host, _| host.nil? }

    def data_dir = File.join(@root, "database", "local")

    # Two steps in front of those of the servers: the data, and the index made of them.
    def set_up
      step("data") do |line|
        line.detail = "looking at #{slug}"
        repository(line)
        checkout(line)
        slug.split("/").last
      end
      index
      SECRETS.each { |file| settings(File.join(@root, file)) }
    end

    private

    # The block says what the finished line says after the name, and maybe another mark than ok.
    def step(name)
      name = name.ljust(SERVERS.map { |server, *| server.size }.max)
      line = @steps.start(name)
      text, mark = yield line
      line.done("#{name}  #{text}", mark: mark || :ok)
    rescue Exception # rubocop:disable Lint/RescueException -- also Ctrl-C: the line must not stay half drawn
      line&.failed
      raise
    end

    # Its workflow is switched off before the data come: it would check them with the code of dev, not with the one that is worked on. The index
    # it would make is made by `index`.
    def repository(line)
      return if @github.repo_exists?(slug)

      line.detail = "making #{slug}, a copy of #{@config.data_repo_source}"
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

    def checkout(line)
      if File.directory?(File.join(data_dir, ".git"))
        origin = run("git", "-C", data_dir, "remote", "get-url", "origin").strip
        raise Error, "#{data_dir} belongs to #{origin}, not to #{slug}" unless origin.end_with?("#{slug}.git")

        return
      end
      line.detail = "cloning into #{data_dir}"
      run("git", "clone", "--quiet", "git@github.com:#{slug}.git", data_dir)
    end

    # What the editor starts with: the index and the texts of all entries, on the branch `artifacts` (elsewhere the workflow of the data makes them). Without
    # them the Worker reads every entry from GitHub (15 s for 500). Made of what is at GitHub, at every start, with the code that is worked on; what is
    # saved after that the Worker adds by itself. Nothing of the checkout is touched. The apps run without it too: a failure is only said.
    INDEX = %w[index.json entries.ndjson.gz].freeze

    def index
      step("index") do |line|
        make_index(line)
      rescue Error => e
        @steps.note("the editor will start slowly, its index could not be made: #{e.message}", :yellow)
        ["not made", :todo]
      end
    end

    def make_index(line)
      line.detail = "fetching the data"
      git("fetch", "--quiet", "origin")
      commit = git("rev-parse", "origin/main")
      Dir.mktmpdir do |dir|
        line.detail = "reading the entries"
        git("archive", "--output", File.join(dir, "data.tar"), commit)
        run("tar", "-xf", File.join(dir, "data.tar"), "-C", dir)
        run("npm", "run", "--silent", "build-index", "--workspace", "@editor/core", "--", dir, commit, File.join(dir, "made"), chdir: File.join(@root, "editor"))
        line.detail = "publishing"
        publish(INDEX.map { |file| "100644 blob #{git('hash-object', '-w', File.join(dir, 'made', file))}\t#{file}\n" }.join, commit) ? "published" : "up to date"
      end
    end

    # A commit after the last one on the branch; false if it would say the same.
    def publish(files, commit)
      tree = git("mktree", stdin: files)
      last = git("for-each-ref", "--format=%(objectname) %(tree)", "refs/remotes/origin/artifacts").split
      return false if last.last == tree

      made = git("commit-tree", tree, *(["-p", last.first] if last.any?), "-m", "Artifacts of #{commit}")
      git("push", "--quiet", "origin", "#{made}:refs/heads/artifacts")
      true
    end

    def git(*args, **options) = run("git", "-C", data_dir, *args, **options).strip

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

    def run(*command, **options)
      result = @runner.run(*command, **options)
      raise Error, "#{command.first(3).join(' ')}: #{(result.err + result.out).strip}" unless result.ok

      result.out
    end

    def say(text) = @steps.note(text, nil)
  end

  # Runs the servers of Local until Ctrl-C. Each is a step until it can be reached, then a line with its address; after that only what matters is shown
  # (what an app reports, a site built again, a failure), with the name of the server in front. Everything they say is in the log. One that ends does not
  # stop the others. `verbose` shows every line.
  class LocalServers
    # What the tools say in passing: requests that went well, reloads, their own state. Wrangler lists the bindings of a Worker again whenever another one
    # it needs comes or goes.
    NOISE = [/\A\s*\z/, /\A\[wrangler:info\] (Ready on|- http|[A-Z]+ \S+ [1-4]\d\d\b)/, /\A⎔ /, /\AYour Worker has access to/, /\ABinding\s+Resource/, /\Aenv\.\w+ \(/, /\AUsing secrets defined in/, /\[vite\].*(hmr|page reload|optimized|new dependencies)/, /\A\s*➜/, /\AServing http/].freeze
    # Said before a server is ready, this is shown at once: it may never get ready.
    TROUBLE = /\berror\b|\bfailed\b|\A!!/i
    COLOR = /\e\[[\d;]*[A-Za-z]/
    LAST = 30 # lines of a server that ended before it was ready

    def initialize(root, env, servers: Local::SERVERS, urls: {}, out: $stdout, steps: Steps.new(out), log: nil, verbose: false)
      @root = root
      @env = env
      @servers = servers
      @urls = urls
      @steps = steps
      @log = log
      @verbose = verbose
      @width = servers.map { |name, *| name.size }.max
      @lock = Mutex.new
    end

    # The servers whose port somebody listens on already: they were started another way, maybe with other data.
    def taken = @servers.select { |_, _, _, port| open?(port) }

    def run
      @file = @log && File.open(@log, "w").tap { |file| file.sync = true }
      children = []
      @servers.each { |server| children << start(*server) }
      waiting = children.map { |child| child[:wait] }
      waiting.each(&:join)
      @steps.note("\nCtrl-C stops them#{" · everything they say: #{short(@log)}" if @log}\n") if children.any? { |child| child[:ready] }
      children.each { |child| child[:reader].join }
    rescue Interrupt
      @stopping = true
      @steps.stop
      @steps.note("\nstopped")
    ensure
      @stopping = true
      stop(children || [])
      @file&.close
    end

    private

    def start(name, folder, command, port, says = nil)
      read, write = IO.pipe
      env = @urls[name] ? @env.merge("BASE_URL" => @urls[name]) : @env
      pid = Process.spawn(env, *command, chdir: File.join(@root, folder), in: File::NULL, out: write, err: write, pgroup: true)
      write.close
      child = { name: name, pid: pid, said: [], announced: says.nil?, line: @steps.start(name.ljust(@width)) }
      child[:reader] = Thread.new { listen(child, read, says) }
      child[:wait] = Thread.new { wait(child, port) }
      child
    end

    def listen(child, read, says)
      read.each_line { |line| hear(child, line.scrub.gsub(COLOR, "").chomp, says) }
      Process.wait(child[:pid])
      child[:ended] = $?.exitstatus || "stopped"
      child[:wait]&.join
      show(child, "ended (#{child[:ended]})", :red) if child[:ready]
    end

    def hear(child, text, says)
      @lock.synchronize { @file&.puts("#{child[:name].ljust(@width)} | #{text}") }
      child[:said] = (child[:said] << text).last(LAST) unless child[:ready]
      child[:announced] ||= text.match?(says)
      return show(child, text) if @verbose
      return if child[:ready] ? NOISE.any? { |noise| text.match?(noise) } : !text.match?(TROUBLE)

      show(child, text.gsub("#{@root}/", ""))
    end

    # Until the server can be reached, or has ended before.
    def wait(child, port)
      sleep 0.1 until child[:ended] || (child[:announced] && open?(port))
      return if @stopping

      if child[:ended]
        child[:line].done("#{child[:name].ljust(@width)}  ended (#{child[:ended]})", mark: :failed)
        child[:said].each { |text| show(child, text) } unless @verbose
      else
        child[:ready] = true
        child[:line].done("#{child[:name].ljust(@width)}  #{@urls[child[:name]] || "http://localhost:#{port}"}")
      end
    end

    def show(child, text, color = nil)
      return if @stopping

      color ||= :red if text.match?(TROUBLE)
      @steps.note("#{@steps.painted(child[:name].ljust(@width), :dim)}  #{color ? @steps.painted(text, color) : text}", nil)
    end

    def short(path) = path.delete_prefix("#{@root}/")

    def open?(port)
      %w[127.0.0.1 ::1].any? { |host| Socket.tcp(host, port, connect_timeout: 1) { true } rescue false }
    end

    def stop(children)
      children.each do |child|
        Process.kill("INT", -child[:pid]) if child[:reader].alive?
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
      children.each { |child| child[:reader].join(5) || (Process.kill("KILL", -child[:pid]) rescue nil) }
    end
  end
end
