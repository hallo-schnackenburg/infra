# frozen_string_literal: true

require_relative "test_helper"

class ReleaseTest < Minitest::Test
  Result = Infra::Runner::Result

  # Answers `gh` calls from a list of [matcher, result-or-array-of-results]; an array is used up one by one (the last one stays).
  class Scripted
    attr_reader :calls

    def initialize(rules)
      @rules = rules
      @calls = []
    end

    def run(*command, **_options)
      @calls << command
      line = command.join(" ")
      rule = @rules.find { |matcher, _| line.include?(matcher) }
      raise "unexpected: #{line}" unless rule

      answer = rule.last
      answer.is_a?(Array) ? (answer.size > 1 ? answer.shift : answer.first) : answer
    end
  end

  def ok(out = "") = Result.new(out: out, err: "", ok: true)

  def pending(checks) = Result.new(out: JSON.generate(checks), err: "", ok: false)

  def release(rules, timeout: 1200)
    @runner = Scripted.new(rules)
    @sleeps = []
    @said = StringIO.new
    Infra::Release.new(Infra::Config.load, @runner, steps: Infra::Steps.new(@said, tty: false), sleeper: ->(s) { @sleeps << s }, poll: 10, timeout: timeout)
  end

  PASSED = [{ "name" => "test", "bucket" => "pass" }, { "name" => "from-staging", "bucket" => "pass" }].freeze

  def test_it_makes_the_pull_request_waits_for_the_checks_merges_and_waits_for_the_deploy
    rules = [
      ["pr list", ok("")],
      ["--jq .ahead_by", ok("2\n")],
      ["compare/main...staging --jq .commits", ok("first change\nsecond change\n")],
      ["pr create", ok("https://github.com/hallo-schnackenburg/editor/pull/7\n")],
      ["pr checks", [pending([{ "name" => "test", "bucket" => "pending" }]), ok(JSON.generate(PASSED))]],
      ["pr merge", ok],
      ["pr view", ok("abc123\n")],
      ["run list", [ok(JSON.generate([{ "status" => "in_progress", "conclusion" => "", "url" => "u" }])), ok(JSON.generate([{ "status" => "completed", "conclusion" => "success", "url" => "https://github.com/x/runs/1" }]))]]
    ]
    url = release(rules).run("editor")
    assert_equal "https://github.com/x/runs/1", url
    create = @runner.calls.find { |c| c[1..2] == %w[pr create] }
    assert_equal ["--repo", "hallo-schnackenburg/editor", "--base", "main", "--head", "staging"], create[3, 6]
    assert_includes create, "- first change\n- second change"
    assert_includes @runner.calls, ["gh", "pr", "merge", "7", "--repo", "hallo-schnackenburg/editor", "--merge"]
    assert_includes @runner.calls.flatten, "--commit"
    assert_equal ["hallo-schnackenburg/editor", "… Pull request from staging into main", "✓ Pull request #7 (2 commits)", "… Checks: test, from-staging", "✓ Checks: test, from-staging",
                  "… Merge into main", "✓ Merged into main", "… Deploy of production", "✓ Production is live"], @said.string.lines.map(&:chomp).reject(&:empty?)
    assert_equal [10, 10], @sleeps # once for the pending check, once for the running deploy
  end

  def test_an_open_pull_request_is_taken
    rules = [["--jq .ahead_by", ok("1\n")], ["pr list", ok("9\n")], ["pr checks", ok(JSON.generate(PASSED))], ["pr merge", ok], ["pr view", ok("abc\n")],
             ["run list", ok(JSON.generate([{ "status" => "completed", "conclusion" => "success", "url" => "u" }]))]]
    release(rules).run("id")
    refute(@runner.calls.any? { |c| c[1..2] == %w[pr create] })
    assert_includes @runner.calls, ["gh", "pr", "merge", "9", "--repo", "hallo-schnackenburg/id", "--merge"]
    assert_includes @said.string, "✓ Pull request #9 (1 commit)"
  end

  def test_nothing_new_on_dev_stops_before_a_pull_request_is_made
    error = assert_raises(Infra::Release::Error) { release([["pr list", ok("")], ["--jq .ahead_by", ok("0\n")]]).run("editor") }
    assert_includes error.message, "staging has nothing that main does not have yet"
  end

  def test_a_failed_check_stops_and_nothing_is_merged
    rules = [["--jq .ahead_by", ok("1\n")], ["pr list", ok("9\n")], ["pr checks", pending([{ "name" => "test", "bucket" => "fail" }, { "name" => "from-staging", "bucket" => "pass" }])]]
    error = assert_raises(Infra::Release::Error) { release(rules).run("editor") }
    assert_includes error.message, "the check test failed"
    assert_includes error.message, "pull/9/checks"
    assert_includes @said.string, "✗ Checks: test, from-staging"
    refute(@runner.calls.any? { |c| c[1..2] == %w[pr merge] })
  end

  def test_checks_that_never_finish_time_out
    rules = [["--jq .ahead_by", ok("1\n")], ["pr list", ok("9\n")], ["pr checks", pending([{ "name" => "test", "bucket" => "pending" }])]]
    error = assert_raises(Infra::Release::Error) { release(rules, timeout: 30).run("editor") }
    assert_includes error.message, "did not finish in 0 minutes"
    assert_equal [10, 10, 10], @sleeps
  end

  def test_a_failed_deploy_names_the_run
    rules = [["--jq .ahead_by", ok("1\n")], ["pr list", ok("9\n")], ["pr checks", ok(JSON.generate(PASSED))], ["pr merge", ok], ["pr view", ok("abc\n")],
             ["run list", ok(JSON.generate([{ "status" => "completed", "conclusion" => "failure", "url" => "https://github.com/x/runs/2" }]))]]
    error = assert_raises(Infra::Release::Error) { release(rules).run("editor") }
    assert_includes error.message, "deploy of production failed (failure): https://github.com/x/runs/2"
  end

  def test_what_is_on_dev_is_merged_into_staging_and_its_deploy_is_waited_for
    rules = [["repos/hallo-schnackenburg/editor/merges", ok("abc\n")], ["run list", ok(JSON.generate([{ "status" => "completed", "conclusion" => "success", "url" => "u" }]))]]
    assert_equal "u", release(rules).stage("editor")
    assert_includes @runner.calls.first.join(" "), "-f base=staging -f head=dev"
    assert_includes @runner.calls.last.join(" "), "--branch staging --commit abc"
  end

  def test_nothing_is_waited_for_when_staging_has_all_of_dev
    assert_nil release([["/merges", ok("")]]).stage("id")
    assert_equal 1, @runner.calls.size
  end

  def test_a_failed_deploy_of_staging_is_named
    rules = [["/merges", ok("abc\n")], ["run list", ok(JSON.generate([{ "status" => "completed", "conclusion" => "failure", "url" => "u" }]))]]
    assert_includes assert_raises(Infra::Release::Error) { release(rules).stage("id") }.message, "deploy of staging failed (failure): u"
  end

  def test_only_apps_with_a_dev_branch_can_be_released
    assert_includes assert_raises(Infra::Release::Error) { release([]).run("news") }.message, "does not release through the branches dev and staging"
    assert_includes assert_raises(Infra::Release::Error) { release([]).run("nope") }.message, "unknown app nope"
  end

  def test_a_failing_gh_call_is_raised_with_its_message
    rules = [["--jq .ahead_by", Result.new(out: "", err: "gh: Could not resolve to a Repository (HTTP 404)", ok: false)]]
    assert_includes assert_raises(Infra::Release::Error) { release(rules).run("editor") }.message, "HTTP 404"
  end
end
