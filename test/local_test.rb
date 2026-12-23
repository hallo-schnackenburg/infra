# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# The environment of a developer (bin/infra local): a data repository of their own, and the local Workers told to use it.
class LocalTest < Minitest::Test
  Result = Infra::Runner::Result

  class Runner
    attr_reader :calls

    def initialize(there:) = (@there, @calls = there, [])

    def run(*command, **)
      @calls << command.join(" ")
      case command.join(" ")
      when %r{\Agh api repos/\S+ --jq \.full_name} then @there ? ok("x") : Result.new(out: "", err: "Not Found (HTTP 404)", ok: false)
      when /installations/ then ok(command.include?("PUT") ? "" : JSON.generate("id" => 7, "app_slug" => "schnackenburg-editor-dev", "repository_selection" => "selected"))
      when /--jq \.id/ then ok("42\n")
      else ok("token\n")
      end
    end

    def ok(out) = Result.new(out: out, err: "", ok: true)
  end

  def in_root(text)
    Dir.mktmpdir do |root|
      Infra::Local::SECRETS.each do |file|
        FileUtils.mkdir_p(File.dirname(File.join(root, file)))
        File.write(File.join(root, file), text)
      end
      yield root
    end
  end

  def set_up(root, there: false)
    runner = Runner.new(there: there)
    Infra::Local.new(Infra::Config.load, root, "sven", github: Infra::GitHub.new(runner), runner: runner, out: StringIO.new).set_up
    runner.calls
  end

  def test_the_data_are_a_copy_whose_workflow_is_off_before_they_come
    in_root("A=1\n") do |root|
      calls = set_up(root)
      off = calls.index { |c| c.include?("database-local-sven/actions/permissions") && c.include?("enabled=false") }
      push = calls.index { |c| c.include?(" push ") }
      assert off < push
      assert(calls.any? { |c| c.start_with?("gh api -X POST orgs/hallo-schnackenburg/repos") && c.include?("name=database-local-sven") })
      refute(calls.any? { |c| c.include?("push") && c.include?("database-dev") })
      assert(calls.any? { |c| c.include?("user/installations/7/repositories/42") })
    end
  end

  def test_the_workers_get_the_own_data_and_delete_no_pictures_and_the_rest_stays
    in_root("SECRET=a=b\nDATA_REPO=hallo-schnackenburg/database-dev\nLAST=1") do |root|
      2.times { set_up(root, there: true) }
      Infra::Local::SECRETS.each do |file|
        assert_equal "SECRET=a=b\nDATA_REPO=hallo-schnackenburg/database-local-sven\nLAST=1\nKEEP_FILES=on\n", File.read(File.join(root, file))
      end
    end
  end

  def test_what_is_there_is_not_made_again
    in_root("A=1\n") { |root| refute(set_up(root, there: true).any? { |c| c.include?("POST") || c.include?(" push ") }) }
  end

  # Real git with a repository in a folder instead of GitHub; the editor's script is replaced by one that writes what it was given.
  class GitRunner < Infra::Runner
    attr_accessor :fails

    def run(*command, **options)
      return super unless command.first == "npm"
      return Result.new(out: "", err: "no editor", ok: false) if fails

      dir, commit, out = command.last(3)
      FileUtils.mkdir_p(out)
      File.write(File.join(out, "index.json"), "#{commit} #{File.read(File.join(dir, 'a.yaml'))}")
      File.write(File.join(out, "entries.ndjson.gz"), "\x1F\x8B\xFF".b)
      Result.new(out: "", err: "", ok: true)
    end
  end

  def with_data
    in_root("A=1\n") do |root|
      remote = File.join(root, "hallo-schnackenburg", "database-local-sven.git")
      data = File.join(root, "database", "local")
      git = lambda do |*args, at: data|
        out, status = Open3.capture2e("git", "-C", at, "-c", "user.name=T", "-c", "user.email=t@example.de", *args)
        assert status.success?, out
        out.strip
      end
      FileUtils.mkdir_p([remote, data])
      git.call("init", "--quiet", "--bare", "--initial-branch=main", at: remote)
      git.call("init", "--quiet", "--initial-branch=main")
      git.call("config", "user.name", "T")
      git.call("config", "user.email", "t@example.de")
      git.call("remote", "add", "origin", remote)
      save = lambda do |text|
        File.write(File.join(data, "a.yaml"), text)
        git.call("add", ".")
        git.call("commit", "--quiet", "-m", "x")
        git.call("push", "--quiet", "origin", "main")
      end
      runner = GitRunner.new
      out = StringIO.new
      start = -> { Infra::Local.new(Infra::Config.load, root, "sven", github: Struct.new(:there) { def repo_exists?(_) = there }.new(true), runner: runner, out: out).set_up }
      yield start, save, ->(*args) { git.call(*args, at: remote) }, git, runner, out
    end
  end

  def test_the_index_of_what_is_at_github_is_published_once_and_again_after_a_change
    with_data do |start, save, remote, git, _, out|
      save.call("one")
      File.write(File.join(git.call("rev-parse", "--show-toplevel"), "a.yaml"), "not saved yet")
      2.times { start.call }
      assert_operator out.string.index("✓ index     published"), :<, out.string.index("✓ index     up to date")
      assert_includes out.string, "✓ data      database-local-sven\n"
      assert_equal "#{remote.call('rev-parse', 'main')} one", remote.call("show", "artifacts:index.json")
      assert_equal "entries.ndjson.gz\nindex.json", remote.call("ls-tree", "--name-only", "artifacts")
      assert_equal "1", remote.call("rev-list", "--count", "artifacts")
      assert_equal ["main", "M a.yaml"], [git.call("branch", "--show-current"), git.call("status", "--short")]
      save.call("two")
      start.call
      assert_equal ["2", true], [remote.call("rev-list", "--count", "artifacts"), remote.call("show", "artifacts:index.json").end_with?(" two")]
    end
  end

  def test_without_the_index_the_apps_start_all_the_same
    with_data do |start, save, _, _, runner, out|
      save.call("one")
      runner.fails = true
      start.call
      assert_includes out.string, "no editor"
      assert_includes out.string, "• index     not made\n"
    end
  end

  def test_the_data_are_pulled_for_all_and_a_failure_is_said_once
    with_data do |_, save, remote, git, runner, _|
      save.call("one")
      git.call("branch", "--set-upstream-to=origin/main")
      save.call("two")
      git.call("reset", "--quiet", "--hard", "HEAD~1")
      out = StringIO.new
      data = git.call("rev-parse", "--show-toplevel")
      pull = Infra::LocalPull.new(data, steps: Infra::Steps.new(out), runner: runner)
      pull.pull
      assert_equal [remote.call("rev-parse", "main"), ""], [git.call("rev-parse", "HEAD"), out.string]
      git.call("remote", "set-url", "origin", "/nowhere")
      2.times { pull.pull }
      assert_equal 1, out.string.scan("not up to date").size
      git.call("remote", "set-url", "origin", remote.call("rev-parse", "--absolute-git-dir"))
      2.times { pull.pull }
      assert_equal 1, out.string.scan("up to date again").size
    end
  end

  def test_the_sites_do_not_pull_by_themselves
    assert_equal "0", Infra::Local.new(Infra::Config.load, "/", "sven", github: nil).site_env["PULL_INTERVAL"]
  end

  def test_a_port_in_use_is_named
    server = TCPServer.new("127.0.0.1", 0)
    busy = ["busy", ".", ["true"], server.addr[1]]
    free = ["free", ".", ["true"], TCPServer.open("127.0.0.1", 0) { |other| other.addr[1] }]
    assert_equal [busy], Infra::LocalServers.new("/", {}, servers: [busy, free]).taken
  ensure
    server&.close
  end

  def servers(*scripts, log: nil, verbose: false)
    Dir.mktmpdir do |root|
      out = StringIO.new
      list = scripts.map { |name, script, port, says| [name, ".", ["ruby", "-e", script], port || script[/'127\.0\.0\.1', (\d+)/, 1].to_i, says] }
      Infra::LocalServers.new(root, { "CONTENTS_DIR" => "/data" }, servers: list, out: out, log: log && File.join(root, "log"), verbose: verbose).run
      yield out.string, (File.read(File.join(root, "log")) if log)
    end
  end

  def free_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }

  # A server that is up for a moment and says something before and after.
  def server(before, after, port)
    "$stdout.sync = true; require 'socket'; puts #{before.inspect}; s = TCPServer.new('127.0.0.1', #{port}); sleep 0.5; puts #{after.inspect}; sleep 0.2"
  end

  def test_only_the_address_and_what_matters_is_shown_and_the_log_has_everything
    port = free_port
    after = ["[wrangler:info] GET / 200 OK (3ms)", "[wrangler:info] GET /me 401 Unauthorized (3ms)", "[wrangler:info] GET /x 500 Internal Server Error (3ms)", "", "Dein Code: 123"]
    servers(["one", server("\e[33mbindings\e[0m", after, port)], log: true) do |out, log|
      assert_includes out, "✓ one  http://localhost:#{port}\n"
      assert_includes out, "one  [wrangler:info] GET /x 500"
      assert_includes out, "one  Dein Code: 123\n"
      %w[bindings 200 401].each { |text| refute_includes out, text }
      %w[bindings 200 401 500].each { |text| assert_includes log, text }
      assert_includes log, "one | bindings\n"
    end
  end

  def test_an_app_with_a_name_is_shown_by_it_and_knows_it
    Dir.mktmpdir do |root|
      out = StringIO.new
      list = [["one", ".", ["ruby", "-e", "puts ENV['BASE_URL']; exit 3"], 1], ["two", ".", ["ruby", "-e", server("a", "b", port = free_port)], port]]
      Infra::LocalServers.new(root, {}, servers: list, out: out, urls: { "one" => "http://one.x.localhost", "two" => "http://two.x.localhost" }).run
      assert_includes out.string, "one  http://one.x.localhost\n"
      assert_includes out.string, "✓ two  http://two.x.localhost\n"
    end
  end

  def test_the_bindings_wrangler_lists_again_are_not_shown
    table = ["⎔ Connection status updated", "Your Worker has access to the following bindings:", "Binding                Resource                  Mode",
             "env.HUB (Hub, defined in schnackenburg-editor-worker)   Durable Object   local [connected]", 'env.S3_BUCKET ("(hidden)")   Environment Variable   local', "[wrangler:info] - http://127.0.0.1:8790"]
    servers(["one", server("a", table + ["env is missing"], free_port)]) do |out|
      assert_equal ["one  env is missing"], out.lines.map(&:chomp).grep(/\Aone  (?!ended)/)
    end
  end

  def test_every_line_is_shown_when_asked_for
    servers(["one", server("bindings", "[wrangler:info] GET / 200 OK (3ms)", free_port)], verbose: true) do |out|
      %w[bindings 200].each { |text| assert_includes out, text }
    end
  end

  def test_a_server_is_ready_when_it_says_so
    servers(["one", server("table", ["more of the table", "Ready on x", "hello"], port = free_port), port, /Ready on/]) do |out|
      refute_includes out, "table"
      assert_operator out.index("✓ one"), :<, out.index("one  ended")
    end
  end

  def test_one_that_ends_before_it_is_ready_shows_what_it_said_and_gets_the_data
    servers(["one", "puts ENV['CONTENTS_DIR']; exit 3", free_port], ["three", server("a", "b", free_port)]) do |out|
      assert_includes out, "✗ one    ended (3)\n"
      assert_includes out, "one    /data\n"
      assert_includes out, "✓ three"
    end
  end
end
