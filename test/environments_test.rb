# frozen_string_literal: true

require_relative "test_helper"

# The short-lived environments (pr-<number>, local-<name>): names, what a plan of one holds, taking one down, finding the stale ones.
class EnvironmentsTest < Minitest::Test
  Result = Infra::Runner::Result

  # Answers gh and wrangler from lists; records the commands.
  class Runner
    attr_reader :calls

    def initialize(databases: [], repos: [], org_repos: [], open_prs: [], secrets: [])
      @databases = databases
      @repos = repos
      @org_repos = org_repos
      @open_prs = open_prs
      @secrets = secrets
      @calls = []
    end

    def run(*command, chdir: nil, stdin: nil, env: nil)
      @calls << command
      case command
      in ["npx", "wrangler", "d1", "list", "--json"] then ok(JSON.generate(@databases.map { |name| { "name" => name } }))
      in ["npx", "wrangler", "d1", "create", _] then ok("created 11111111-2222-3333-4444-555555555555\n")
      in ["npx", "wrangler", "d1", "delete", _, "-y"] then ok("")
      in ["npx", "wrangler", "secret", "list", "--format", "json", *] then ok(JSON.generate(@secrets.map { |name| { "name" => name } }))
      in ["npx", "wrangler", "secret", "bulk", *] then ok("")
      in ["gh", "api", "-X", "POST", %r{\Aorgs/.+/repos\z}, *] then ok("{}")
      in ["gh", "auth", "token"] then ok("gh-token\n")
      in ["git", *] then ok("")
      in ["gh", "api", "-X", "DELETE", _] then ok("")
      in ["gh", "api", %r{\Aorgs/.+/repos\z}, "--paginate", "--jq", _] then ok(@org_repos.join("\n"))
      in ["gh", "api", %r{\Arepos/(.+)\z}, "--jq", ".full_name"]
        slug = command[2].delete_prefix("repos/")
        @repos.include?(slug) ? ok(slug) : Result.new(out: "", err: "gh: Not Found (HTTP 404)", ok: false)
      in ["gh", "pr", "list", "-R", _, *] then ok(@open_prs.join("\n"))
      end
    end

    private

    def ok(out) = Result.new(out: out, err: "", ok: true)
  end

  # Cloudflare: the Workers that exist; records the calls.
  class Http
    attr_reader :calls

    def initialize(workers = [])
      @workers = workers
      @calls = []
    end

    def call(method, url, _headers, _body)
      path = url.sub(%r{\Ahttps://api.cloudflare.com/client/v4/accounts/acc}, "")
      @calls << [method, path]
      result = method == "GET" && path == "/workers/scripts" ? @workers.map { |name| { "id" => name } } : {}
      [200, JSON.generate(success: true, result: result)]
    end
  end

  def setup
    @config = Infra::Config.load
    @root = Dir.mktmpdir
    Fixture.build(@config, @root)
  end

  def teardown = FileUtils.remove_entry(@root)

  def cloudflare(http) = Infra::Cloudflare.new(account_id: "acc", token: "t", http: http)

  def test_names_of_short_lived_environments
    assert @config.ephemeral?("pr-12")
    assert @config.ephemeral?("local-sven")
    refute @config.ephemeral?("dev")
    refute @config.ephemeral?("production")
    refute @config.ephemeral?("pr-")
    refute @config.ephemeral?("pr-12; rm")
    refute @config.ephemeral?("local-")
    assert @config.valid_env?("pr-7")
    assert @config.valid_env?("staging")
    refute @config.ephemeral?("staging")
    refute @config.valid_env?("elsewhere")
  end

  def test_names_follow_the_environment
    assert_equal "schnackenburg-editor-worker-pr-12", @config.name("editor", :worker, "pr-12")
    assert_equal "hallo-schnackenburg-dev/database-pr-12", @config.data_repo_slug("pr-12")
    assert_equal "hallo-schnackenburg/database-local-sven", @config.data_repo_slug("local-sven")
    assert_equal "#{@config.org}/database-dev", @config.data_repo_source
    assert_equal @config.bucket("dev"), @config.bucket("pr-12")
    assert_nil @config.host("editor", "pr-12")
    assert_nil @config.host("news", "pr-12")
  end

  def test_a_plan_of_a_short_lived_environment_has_no_domains_dns_or_global_items
    runner = Runner.new
    plan = Infra::Plan.new(@config, @root, "pr-12", cloudflare: cloudflare(Http.new), github: Infra::GitHub.new(runner), runner: runner, only: nil).build
    kinds = plan.items.map(&:kind).uniq
    assert_empty kinds & %w[pages domain dns ruleset branch bucket mail app]
    assert_includes kinds, "d1"
    assert_includes kinds, "data"
    assert_equal "create", plan.items.find { |i| i.kind == "data" }.status.to_s
    assert_equal "schnackenburg-id-pr-12", plan.items.find { |i| i.kind == "d1" }.title
  end

  def test_secrets_of_a_worker_that_is_not_deployed_yet_wait_for_the_deploy
    runner = Runner.new
    def runner.run(*command, **rest)
      return Result.new(out: "", err: "Worker \"x\" not found.", ok: false) if command[0, 3] == %w[npx wrangler secret] && command[3] == "list"

      super
    end
    plan = Infra::Plan.new(@config, @root, "pr-12", cloudflare: cloudflare(Http.new), github: Infra::GitHub.new(runner), runner: runner).build
    assert_equal [:later], plan.items.select { |i| i.kind == "secret" }.map(&:status).uniq
    assert_empty plan.items.select { |i| i.status == :manual }
  end

  def test_an_existing_clone_is_ok
    runner = Runner.new(repos: ["hallo-schnackenburg-dev/database-pr-12"], databases: ["schnackenburg-id-pr-12"])
    plan = Infra::Plan.new(@config, @root, "pr-12", cloudflare: cloudflare(Http.new), github: Infra::GitHub.new(runner), runner: runner).build
    assert_equal [:ok], plan.items.select { |i| i.kind == "data" }.map(&:status)
  end

  def test_only_leaves_the_clone_out_unless_the_editor_is_named
    runner = Runner.new
    plan = Infra::Plan.new(@config, @root, "pr-12", cloudflare: cloudflare(Http.new), github: Infra::GitHub.new(runner), runner: runner, only: ["id"]).build
    refute_includes plan.items.map(&:kind), "data"
    plan = Infra::Plan.new(@config, @root, "pr-12", cloudflare: cloudflare(Http.new), github: Infra::GitHub.new(runner), runner: runner, only: [@config.data_repo_app]).build
    assert_includes plan.items.map(&:kind), "data"
  end

  def test_destroy_refuses_dev_and_production
    %w[dev production staging].each do |env|
      assert_raises(Infra::Destroy::Refused) do
        Infra::Destroy.new(@config, @root, env, cloudflare: cloudflare(Http.new), github: Infra::GitHub.new(Runner.new))
      end
    end
  end

  def test_destroy_deletes_what_belongs_to_the_environment_and_nothing_else
    http = Http.new(%w[schnackenburg-editor-worker-pr-12 schnackenburg-editor-worker-pr-13 schnackenburg-editor-worker-dev schnackenburg-id-worker-pr-12])
    runner = Runner.new(databases: %w[schnackenburg-id-pr-12 schnackenburg-id-pr-13 schnackenburg-id-dev], repos: ["hallo-schnackenburg-dev/database-pr-12"])
    destroy = Infra::Destroy.new(@config, @root, "pr-12", cloudflare: cloudflare(http), github: Infra::GitHub.new(runner), runner: runner).build
    assert_equal [%w[d1 schnackenburg-id-pr-12], %w[data hallo-schnackenburg-dev/database-pr-12], %w[worker schnackenburg-editor-worker-pr-12], %w[worker schnackenburg-id-worker-pr-12]],
                 destroy.items.map { |i| [i.kind, i.title] }.sort
    refute(http.calls.any? { |method, _| method == "DELETE" }, "building the list deletes nothing")
    destroy.run
    assert_equal [["DELETE", "/workers/scripts/schnackenburg-editor-worker-pr-12?force=true"], ["DELETE", "/workers/scripts/schnackenburg-id-worker-pr-12?force=true"]], http.calls.select { |m, _| m == "DELETE" }.sort
    assert_includes runner.calls, ["gh", "api", "-X", "DELETE", "repos/hallo-schnackenburg-dev/database-pr-12"]
    assert_includes runner.calls, ["npx", "wrangler", "d1", "delete", "schnackenburg-id-pr-12", "-y"]
    refute(runner.calls.any? { |c| c.include?("schnackenburg-id-pr-13") && c.include?("delete") })
  end

  def test_destroy_has_nothing_to_do_when_nothing_exists
    runner = Runner.new
    destroy = Infra::Destroy.new(@config, @root, "pr-99", cloudflare: cloudflare(Http.new), github: Infra::GitHub.new(runner), runner: runner).build
    assert_empty destroy.items
  end

  def test_prune_finds_the_environments_of_closed_pull_requests_only
    http = Http.new(%w[schnackenburg-editor-worker-pr-12 schnackenburg-editor-worker-pr-13 schnackenburg-editor-worker-dev schnackenburg-editor-worker-local-sven])
    runner = Runner.new(databases: %w[schnackenburg-id-pr-14 schnackenburg-id-dev], org_repos: %w[database-pr-12 database-local-sven other], open_prs: [13])
    stale = Infra::Prune.new(@config, @root, cloudflare: cloudflare(http), github: Infra::GitHub.new(runner), runner: runner).stale
    assert_equal [["pr-12", "editor"], ["pr-14", "id"]], stale
  end
end
