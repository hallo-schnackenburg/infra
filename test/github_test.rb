# frozen_string_literal: true

require_relative "test_helper"

class GitHubTest < Minitest::Test
  class Spy
    attr_reader :calls

    def initialize
      @calls = []
    end

    def run(*command, **options)
      @calls << [command, options]
      Infra::Runner::Result.new(out: "1\n", err: "", ok: true)
    end
  end

  def test_installation_calls_use_the_sign_in_of_gh
    spy = Spy.new
    github = Infra::GitHub.new(spy)
    github.add_repo(1, 2)
    assert_equal [["gh", "api", "-X", "PUT", "user/installations/1/repositories/2"]], spy.calls.map(&:first)
  end
end

class GitHubBranchTest < Minitest::Test
  Result = Infra::Runner::Result

  class Scripted
    attr_reader :calls

    def initialize(*results)
      @results = results
      @calls = []
    end

    def run(*command, **_options)
      @calls << command
      @results.shift
    end
  end

  def test_a_ruleset_is_about_the_default_branch_or_the_one_named
    assert_equal ["~DEFAULT_BRANCH"], Infra::GitHub.ruleset("a", "test")[:conditions][:ref_name][:include]
    assert_equal ["refs/heads/dev"], Infra::GitHub.ruleset("a", "test", ref: "refs/heads/dev")[:conditions][:ref_name][:include]
  end

  def test_a_branch_that_is_not_found_does_not_exist_but_other_errors_are_raised
    assert Infra::GitHub.new(Scripted.new(Result.new(out: "dev\n", err: "", ok: true))).branch_exists?("o/r", "dev")
    refute Infra::GitHub.new(Scripted.new(Result.new(out: "", err: "gh: Not Found (HTTP 404)", ok: false))).branch_exists?("o/r", "dev")
    error = assert_raises(Infra::GitHub::Error) { Infra::GitHub.new(Scripted.new(Result.new(out: "", err: "gh: Bad credentials (HTTP 401)", ok: false))).branch_exists?("o/r", "dev") }
    assert_includes error.message, "Bad credentials"
  end

  def test_a_branch_is_made_at_the_tip_of_main
    runner = Scripted.new(Result.new(out: "abc\n", err: "", ok: true), Result.new(out: "{}", err: "", ok: true))
    Infra::GitHub.new(runner).create_branch("o/r", "dev")
    assert_equal ["gh", "api", "repos/o/r/git/ref/heads/main", "--jq", ".object.sha"], runner.calls[0]
    assert_equal ["gh", "api", "-X", "POST", "repos/o/r/git/refs", "-f", "ref=refs/heads/dev", "-f", "sha=abc"], runner.calls[1]
  end
end

class GitHubCloneTest < Minitest::Test
  Result = Infra::Runner::Result

  class Recorder
    attr_reader :calls

    def initialize = @calls = []

    def run(*command, chdir: nil, stdin: nil, env: nil)
      @calls << [command, env]
      Result.new(out: "", err: "", ok: true)
    end
  end

  def test_a_clone_makes_an_empty_repository_and_copies_the_main_branch_with_the_token_of_each_organization
    runner = Recorder.new
    github = Infra::GitHub.new(runner, tokens: { "dev-org" => "sandbox-token", "main-org" => "main-token" })
    github.clone("main-org/data", "dev-org", "data-pr-1")
    create, clone, push = runner.calls
    assert_equal %w[gh api -X POST orgs/dev-org/repos], create[0].first(5)
    assert_equal({ "GH_TOKEN" => "sandbox-token" }, create[1])
    assert_equal %w[git clone --bare --single-branch --branch main https://github.com/main-org/data.git], clone[0].first(7)
    assert_includes push[0], "https://github.com/dev-org/data-pr-1.git"
    assert_includes push[0], "refs/heads/main:refs/heads/main"
    assert_equal Base64.strict_encode64("x-access-token:main-token"), clone[1]["GIT_CONFIG_VALUE_0"].split.last
    assert_equal Base64.strict_encode64("x-access-token:sandbox-token"), push[1]["GIT_CONFIG_VALUE_0"].split.last
    refute(runner.calls.any? { |command, _| command.join(" ").include?("token") })
  end

  def test_a_failed_copy_does_not_print_the_token
    runner = Recorder.new
    def runner.run(*command, **)
      @calls << [command]
      Result.new(out: "", err: "fatal: bad credentials secret-token", ok: !command.include?("clone"))
    end
    error = assert_raises(Infra::GitHub::Error) { Infra::GitHub.new(runner, tokens: { "a" => "secret-token" }).clone("a/x", "a", "y") }
    refute_includes error.message, "secret-token"
  end
end
