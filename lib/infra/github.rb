# frozen_string_literal: true

require "base64"
require "json"
require "tmpdir"

module Infra
  # The rulesets of a repository and the installations of GitHub Apps, through the `gh` command (which has the sign-in).
  class GitHub
    class Error < StandardError; end

    # `tokens` maps an organization to the token to use there; the others use what `gh` has (GH_TOKEN or its sign-in).
    def initialize(runner, tokens: {})
      @runner = runner
      @tokens = tokens
    end

    def ruleset_names(repo)
      result = @runner.run("gh", "api", "repos/#{repo}/rulesets", "--jq", ".[].name")
      raise Error, "gh api repos/#{repo}/rulesets: #{result.err.strip}" unless result.ok

      result.out.split("\n").map(&:strip).reject(&:empty?)
    end

    # The installation of the GitHub App `slug` in the organization (a Hash with permissions and events), or nil if it is not installed. Needs a token
    # that may list the installations of the organization (an owner of it).
    def installation(org, slug)
      result = @runner.run("gh", "api", "orgs/#{org}/installations", "--paginate", "--jq", ".installations[]")
      raise Error, "gh api orgs/#{org}/installations: #{result.err.strip}" unless result.ok

      result.out.each_line.map { |line| JSON.parse(line) unless line.strip.empty? }.compact.find { |installation| installation["app_slug"] == slug }
    end

    # The names of the Actions secrets of a repository (GitHub never gives the values).
    # The names of the Actions secrets of a repository, or of one of its environments (`env`).
    def secret_names(repo, env: nil)
      scope = env ? ["--env", env] : []
      result = @runner.run("gh", "secret", "list", "-R", repo, *scope, "--json", "name", "--jq", ".[].name")
      raise Error, "gh secret list -R #{repo} #{scope.join(' ')}: #{result.err.strip}".squeeze(" ") unless result.ok

      result.out.split("\n").map(&:strip).reject(&:empty?)
    end

    # Sets an Actions secret (of the environment `env`); the value goes in through stdin, never on the command line.
    def set_secret(repo, name, value, env: nil)
      scope = env ? ["--env", env] : []
      result = @runner.run("gh", "secret", "set", name, "-R", repo, *scope, stdin: value)
      raise Error, "gh secret set #{name} -R #{repo} #{scope.join(' ')}: #{result.err.strip}".squeeze(" ") unless result.ok
    end

    # The Actions variables of a repository: { name => value } (variables are not secret; the workflows read them as vars.<name>).
    def variables(repo)
      result = @runner.run("gh", "variable", "list", "-R", repo, "--json", "name,value")
      raise Error, "gh variable list -R #{repo}: #{result.err.strip}" unless result.ok

      JSON.parse(result.out.strip.empty? ? "[]" : result.out).to_h { |v| [v["name"], v["value"]] }
    end

    def set_variable(repo, name, value)
      result = @runner.run("gh", "variable", "set", name, "-R", repo, "--body", value)
      raise Error, "gh variable set #{name} -R #{repo}: #{result.err.strip}" unless result.ok
    end

    # Whether a repository has the deployment environment `env` (where environment secrets live), and making it (safe to repeat).
    def environment?(repo, env) = @runner.run("gh", "api", "repos/#{repo}/environments/#{env}", "--jq", ".name").ok

    def create_environment(repo, env)
      result = @runner.run("gh", "api", "-X", "PUT", "repos/#{repo}/environments/#{env}")
      raise Error, "gh api -X PUT repos/#{repo}/environments/#{env}: #{result.err.strip}" unless result.ok
    end

    # The names of the repositories an installation reaches, or nil when `gh` cannot tell (GitHub lets only a GitHub App user token list them).
    def installation_repos(id)
      result = @runner.run("gh", "api", "user/installations/#{id}/repositories", "--paginate", "--jq", ".repositories[].name")
      return nil unless result.ok

      result.out.split("\n").map(&:strip).reject(&:empty?)
    end

    def repo_id(repo)
      result = @runner.run("gh", "api", "repos/#{repo}", "--jq", ".id")
      raise Error, "gh api repos/#{repo}: #{result.err.strip}" unless result.ok

      result.out.strip
    end

    # Adds a repository to the installation (the same call again changes nothing). Needs a token that may do it (admin of the repository).
    def add_repo(installation_id, repo_id)
      result = @runner.run("gh", "api", "-X", "PUT", "user/installations/#{installation_id}/repositories/#{repo_id}")
      raise Error, "gh api -X PUT user/installations/#{installation_id}/repositories/#{repo_id}: #{(result.err + result.out).strip}" unless result.ok
    end

    # Whether the repository exists (false on 404, an error for anything else).
    def repo_exists?(slug)
      result = @runner.run("gh", "api", "repos/#{slug}", "--jq", ".full_name")
      return true if result.ok
      return false if result.err.include?("404") || result.err.include?("Not Found")

      raise Error, "gh api repos/#{slug}: #{result.err.strip}"
    end

    # A new public repository with a first commit (its README).
    def create_repo(slug, description)
      org, name = slug.split("/")
      result = @runner.run("gh", "api", "-X", "POST", "orgs/#{org}/repos", "-f", "name=#{name}", "-f", "description=#{description}", "-F", "auto_init=true")
      raise Error, "gh api -X POST orgs/#{org}/repos: #{(result.err + result.out).strip}" unless result.ok
    end

    # The names of the repositories that may use an Actions secret of the organization, or nil when all may.
    def org_secret_repos(org, name)
      visibility = @runner.run("gh", "api", "orgs/#{org}/actions/secrets/#{name}", "--jq", ".visibility")
      raise Error, "gh api orgs/#{org}/actions/secrets/#{name}: #{visibility.err.strip}" unless visibility.ok
      return nil unless visibility.out.strip == "selected"

      result = @runner.run("gh", "api", "orgs/#{org}/actions/secrets/#{name}/repositories", "--paginate", "--jq", ".repositories[].name")
      raise Error, "gh api orgs/#{org}/actions/secrets/#{name}/repositories: #{result.err.strip}" unless result.ok

      result.out.split("\n").map(&:strip).reject(&:empty?)
    end

    def allow_org_secret(org, name, repo_id)
      result = @runner.run("gh", "api", "-X", "PUT", "orgs/#{org}/actions/secrets/#{name}/repositories/#{repo_id}")
      raise Error, "gh api -X PUT orgs/#{org}/actions/secrets/#{name}/repositories/#{repo_id}: #{(result.err + result.out).strip}" unless result.ok
    end

    # Whether a file is on the default branch of a repository.
    def file_exists?(repo, path)
      result = @runner.run("gh", "api", "repos/#{repo}/contents/#{path}", "--jq", ".sha")
      return true if result.ok
      return false if result.err.include?("404") || result.err.include?("Not Found")

      raise Error, "gh api repos/#{repo}/contents/#{path}: #{result.err.strip}"
    end

    # Writes a new file on the default branch (one commit by the sign-in of `gh`); the content goes in through stdin.
    def create_file(repo, path, content, message)
      body = JSON.generate(message: message, content: Base64.strict_encode64(content))
      result = @runner.run("gh", "api", "-X", "PUT", "repos/#{repo}/contents/#{path}", "--input", "-", stdin: body)
      raise Error, "gh api -X PUT repos/#{repo}/contents/#{path}: #{(result.err + result.out).strip}" unless result.ok
    end

    # A clone of the repository in another organization: an empty repository there, filled with the default branch of the source (a mirror, not a fork:
    # a token reaches one organization only, so a fork would need one that reads the source and writes the target; the two tokens are used one at a time).
    # The tokens go to git through its environment, never onto a command line.
    def clone(source, org, name, branch: "main", public: false, before_push: nil)
      result = @runner.run("gh", "api", "-X", "POST", "orgs/#{org}/repos", "-f", "name=#{name}", "-F", "private=#{!public}", env: env_for(org))
      raise Error, "gh api -X POST orgs/#{org}/repos: #{(result.err + result.out).strip}" unless result.ok

      before_push&.call
      Dir.mktmpdir("infra-clone") do |dir|
        git(%W[git clone --bare --single-branch --branch #{branch} https://github.com/#{source}.git #{dir}/repo.git], source.split("/").first)
        git(%W[git -C #{dir}/repo.git push https://github.com/#{org}/#{name}.git refs/heads/#{branch}:refs/heads/#{branch}], org)
      end
    end

    # Needs the scope delete_repo of the sign-in of `gh` (or a token that may administer the repository).
    def delete_repo(slug)
      result = @runner.run("gh", "api", "-X", "DELETE", "repos/#{slug}", env: env_for(slug.split("/").first))
      raise Error, "gh api -X DELETE repos/#{slug}: #{(result.err + result.out).strip}" unless result.ok
    end

    def repos_of_org(org)
      result = @runner.run("gh", "api", "orgs/#{org}/repos", "--paginate", "--jq", ".[].name")
      raise Error, "gh api orgs/#{org}/repos: #{result.err.strip}" unless result.ok

      result.out.split("\n").map(&:strip).reject(&:empty?)
    end

    def open_pull_requests(repo)
      result = @runner.run("gh", "pr", "list", "-R", repo, "--state", "open", "--limit", "200", "--json", "number", "--jq", ".[].number")
      raise Error, "gh pr list -R #{repo}: #{result.err.strip}" unless result.ok

      result.out.split("\n").map { |line| Integer(line.strip) }
    end

    # `main` of the repository requires the check `check`; people with the admin role may push to it without (a direct push, as it is done now).
    # `ref` is the branch the ruleset is about: the default branch, or a name like refs/heads/dev.
    def self.ruleset(name, check, ref: "~DEFAULT_BRANCH")
      {
        name: name, target: "branch", enforcement: "active",
        conditions: { ref_name: { include: [ref], exclude: [] } },
        bypass_actors: [{ actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always" }],
        rules: [{ type: "required_status_checks", parameters: { strict_required_status_checks_policy: false, required_status_checks: [{ context: check }] } }]
      }
    end

    def create_required_check(repo, name, check, ref: "~DEFAULT_BRANCH")
      result = @runner.run("gh", "api", "-X", "POST", "repos/#{repo}/rulesets", "--input", "-", stdin: JSON.generate(self.class.ruleset(name, check, ref: ref)))
      raise Error, "gh api -X POST repos/#{repo}/rulesets: #{(result.err + result.out).strip}" unless result.ok
    end

    # name => { id:, include: [the branches it is about] } of the rulesets of a repository.
    def ruleset_details(repo)
      list = @runner.run("gh", "api", "--paginate", "repos/#{repo}/rulesets", "--jq", '.[] | "\(.id)\t\(.name)"')
      raise Error, "gh api repos/#{repo}/rulesets: #{list.err.strip}" unless list.ok

      list.out.each_line.map(&:chomp).reject(&:empty?).to_h do |line|
        id, name = line.split("\t", 2)
        one = @runner.run("gh", "api", "repos/#{repo}/rulesets/#{id}", "--jq", '.conditions.ref_name.include | join(",")')
        raise Error, "gh api repos/#{repo}/rulesets/#{id}: #{one.err.strip}" unless one.ok

        [name, { id: id, include: one.out.strip.split(",") }]
      end
    end

    # Makes an existing ruleset the one that `ruleset(...)` describes (its branch, above all).
    def update_ruleset(repo, id, name, check, ref:)
      result = @runner.run("gh", "api", "-X", "PUT", "repos/#{repo}/rulesets/#{id}", "--input", "-", stdin: JSON.generate(self.class.ruleset(name, check, ref: ref)))
      raise Error, "gh api -X PUT repos/#{repo}/rulesets/#{id}: #{(result.err + result.out).strip}" unless result.ok
    end

    def default_branch(repo)
      result = @runner.run("gh", "api", "repos/#{repo}", "--jq", ".default_branch")
      raise Error, "gh api repos/#{repo}: #{result.err.strip}" unless result.ok

      result.out.strip
    end

    def set_default_branch(repo, branch)
      result = @runner.run("gh", "api", "-X", "PATCH", "repos/#{repo}", "-f", "default_branch=#{branch}")
      raise Error, "gh api -X PATCH repos/#{repo}: #{(result.err + result.out).strip}" unless result.ok
    end

    def branch_exists?(repo, branch)
      result = @runner.run("gh", "api", "repos/#{repo}/branches/#{branch}", "--jq", ".name")
      return true if result.ok
      return false if result.err.include?("404") || result.err.include?("Not Found")

      raise Error, "gh api repos/#{repo}/branches/#{branch}: #{result.err.strip}"
    end

    # Makes the branch `branch` from the tip of `from`.
    def create_branch(repo, branch, from: "main")
      sha = @runner.run("gh", "api", "repos/#{repo}/git/ref/heads/#{from}", "--jq", ".object.sha")
      raise Error, "gh api repos/#{repo}/git/ref/heads/#{from}: #{sha.err.strip}" unless sha.ok

      result = @runner.run("gh", "api", "-X", "POST", "repos/#{repo}/git/refs", "-f", "ref=refs/heads/#{branch}", "-f", "sha=#{sha.out.strip}")
      raise Error, "gh api -X POST repos/#{repo}/git/refs: #{(result.err + result.out).strip}" unless result.ok
    end

    private

    def env_for(org)
      token = @tokens[org]
      token && !token.empty? ? { "GH_TOKEN" => token } : nil
    end

    # git with the token of the organization as an HTTP header (GIT_CONFIG_* is read from the environment: nothing on the command line).
    def git(command, org)
      token = @tokens[org] || token_of_gh
      env = { "GIT_TERMINAL_PROMPT" => "0" }
      env.merge!("GIT_CONFIG_COUNT" => "1", "GIT_CONFIG_KEY_0" => "http.https://github.com/.extraheader",
                 "GIT_CONFIG_VALUE_0" => "AUTHORIZATION: basic #{Base64.strict_encode64("x-access-token:#{token}")}") if token
      result = @runner.run(*command, env: env)
      raise Error, "#{command.first(3).join(' ')}: #{result.err.strip.gsub(token.to_s, '***')}" unless result.ok
    end

    def token_of_gh
      result = @runner.run("gh", "auth", "token")
      result.ok ? result.out.strip : nil
    end
  end
end
