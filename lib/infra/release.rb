# frozen_string_literal: true

require "json"
require "stringio"

module Infra
  # Puts the branch `dev` of a repository live without a click at GitHub: a pull request from `dev` into `main` (the one that is open, or a new one),
  # merged when its required checks are green, then the deploy run of `main` is watched until it is done. All through `gh`.
  class Release
    class Error < StandardError; end

    # `steps` shows what goes on (see Steps). `poll` is the pause between two looks, `timeout` how long a wait may take (both in seconds).
    def initialize(config, runner, steps: Steps.new(StringIO.new), sleeper: ->(seconds) { sleep(seconds) }, poll: 10, timeout: 1200)
      @config = config
      @runner = runner
      @steps = steps
      @sleeper = sleeper
      @poll = poll
      @timeout = timeout
    end

    # Returns the address of the deploy run that went through.
    def run(app)
      settings = @config.apps.fetch(app) { raise Error, "unknown app #{app} (known: #{@config.app_names.join(', ')})" }
      raise Error, "#{app} does not release through a branch dev (dev_branch in infra.yaml)" unless settings["dev_branch"]

      repo = "#{@config.org}/#{settings.fetch('repo')}"
      checks = [settings["required_check"], Plan::DEV_CHECK].compact
      number = sha = url = nil
      @steps.title(repo)
      @steps.step("Pull request from dev into main") do
        number, text = pull_request(repo)
        text
      end
      @steps.step("Checks: #{checks.join(', ')}") { wait_for_checks(repo, number, checks) }
      @steps.step("Merge into main") do
        sha = merge(repo, number)
        "Merged into main"
      end
      @steps.step("Deploy of production") do
        url = wait_for_deploy(repo, sha)
        "Production is live"
      end
      url
    end

    private

    def gh(*args)
      result = @runner.run("gh", *args)
      raise Error, "gh #{args.first(3).join(' ')}: #{(result.err.strip.empty? ? result.out : result.err).strip}" unless result.ok

      result
    end

    # [number, what to say about it]. The workflow release-pr.yml of the repository makes it with the first push to dev; it is made here if it is not there yet.
    def pull_request(repo)
      ahead = gh("api", "repos/#{repo}/compare/main...dev", "--jq", ".ahead_by").out.strip.to_i
      raise Error, "dev has nothing that main does not have yet" if ahead.zero?

      open = gh("pr", "list", "--repo", repo, "--base", "main", "--head", "dev", "--state", "open", "--json", "number", "--jq", ".[0].number").out.strip
      return [open.to_i, "Pull request ##{open} (#{ahead} #{ahead == 1 ? 'commit' : 'commits'})"] unless open.empty?

      subjects = gh("api", "repos/#{repo}/compare/main...dev", "--jq", '.commits[].commit.message | split("\n")[0]').out.lines.map { |line| "- #{line.strip}" }
      created = gh("pr", "create", "--repo", repo, "--base", "main", "--head", "dev", "--title", "Release dev", "--body", subjects.join("\n"))
      number = created.out[%r{/pull/(\d+)}, 1] or raise Error, "gh pr create did not name the pull request: #{created.out.strip}"
      [number.to_i, "Pull request ##{number} (#{ahead} #{ahead == 1 ? 'commit' : 'commits'})"]
    end

    # Waits until every required check is there and has passed; a failed one stops it.
    def wait_for_checks(repo, number, required)
      waited = 0
      loop do
        result = @runner.run("gh", "pr", "checks", number.to_s, "--repo", repo, "--json", "name,bucket") # exits with 8 while checks are pending
        checks = begin
          JSON.parse(result.out)
        rescue JSON::ParserError
          []
        end
        buckets = required.to_h { |name| [name, checks.select { |check| check["name"] == name }.map { |check| check["bucket"] }] }
        failed = buckets.find { |_, states| (states & %w[fail cancel]).any? }
        raise Error, "the check #{failed.first} failed: https://github.com/#{repo}/pull/#{number}/checks" if failed
        return if buckets.values.all? { |states| states.any? && states.all?("pass") }
        raise Error, "the checks (#{required.join(', ')}) did not finish in #{@timeout / 60} minutes: https://github.com/#{repo}/pull/#{number}/checks" if waited >= @timeout

        @sleeper.call(@poll)
        waited += @poll
      end
    end

    # Merges with a merge commit and returns its sha.
    def merge(repo, number)
      gh("pr", "merge", number.to_s, "--repo", repo, "--merge")
      sha = ""
      6.times do
        sha = gh("pr", "view", number.to_s, "--repo", repo, "--json", "mergeCommit", "--jq", ".mergeCommit.oid // empty").out.strip
        return sha unless sha.empty?

        @sleeper.call(@poll)
      end
      raise Error, "GitHub does not name the merge commit of ##{number}"
    end

    def wait_for_deploy(repo, sha)
      waited = 0
      loop do
        out = gh("run", "list", "--repo", repo, "--workflow", "deploy.yml", "--branch", "main", "--commit", sha, "--limit", "1", "--json", "status,conclusion,url").out
        found = JSON.parse(out.strip.empty? ? "[]" : out).first
        if found && found["status"] == "completed"
          raise Error, "the deploy of production failed (#{found['conclusion']}): #{found['url']}" unless found["conclusion"] == "success"

          return found["url"]
        end
        raise Error, "the deploy of production did not finish in #{@timeout / 60} minutes: https://github.com/#{repo}/actions" if waited >= @timeout

        @sleeper.call(@poll)
        waited += @poll
      end
    end
  end
end
