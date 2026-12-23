# frozen_string_literal: true

require_relative "test_helper"
require "timeout"

class PlanTest < Minitest::Test
  UUID = "11111111-2222-3333-4444-555555555555"

  # Answers what Cloudflare knows: the Pages projects with their domains; records every call.
  class FakeHttp
    ALL_SECRETS = %w[JWT_PRIVATE_KEY BREVO_API_KEY ANTHROPIC_API_KEY GITHUB_APP_PRIVATE_KEY GITHUB_CLIENT_SECRET SESSION_SECRET WEBHOOK_SECRET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY UPLOAD_LINK_SECRET DEV_LOGIN_PASSWORD TEST_LOGIN_PASSWORD].freeze
    attr_reader :calls

    attr_writer :rum_sites

    def initialize(projects = {}, domain_states = {})
      @rum_sites = []
      @projects = projects
      @domain_states = domain_states
      @calls = []
    end

    def call(method, url, _headers, body)
      @calls << [method, url.sub(%r{\Ahttps://api.cloudflare.com/client/v4/accounts/acc}, ""), body && JSON.parse(body)]
      path = @calls.last[1]
      result =
        case [method, path]
        in ["GET", %r{\A/pages/projects\?}] then @projects.keys.map { |name| { "name" => name } }
        in ["GET", %r{\A/pages/projects/([^/]+)/domains\z}]
          @projects.fetch(Regexp.last_match(1)).map { |name| { "name" => name }.merge(@domain_states.fetch(name, {})) }
        in ["GET", %r{\A/rum/site_info/list}] then @rum_sites
        in ["POST", "/rum/site_info"] then (@rum_sites << { "site_tag" => "tag-#{@rum_sites.size}", "site_token" => "token-#{@rum_sites.size}" }).last
        else {}
        end
      [200, JSON.generate(success: true, result: result)]
    end
  end

  class FakeRunner
    Result = Infra::Runner::Result
    ALL_SECRETS = %w[JWT_PRIVATE_KEY BREVO_API_KEY ANTHROPIC_API_KEY GITHUB_APP_PRIVATE_KEY GITHUB_CLIENT_SECRET SESSION_SECRET WEBHOOK_SECRET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY UPLOAD_LINK_SECRET DEV_LOGIN_PASSWORD TEST_LOGIN_PASSWORD].freeze
    attr_reader :calls, :stdins, :secret_sets, :variable_sets

    def initialize(databases: [], create_out: "created #{UUID}\n", rulesets: {}, branches: [], installations: [], installations_ok: true, secrets: ALL_SECRETS, secrets_ok: true, bulk_ok: true, app_repos: nil, repo_secrets: {}, default_branch: "dev", ruleset_refs: {}, variables: {}, files: [], missing_repos: [], org_secret_repos: nil)
      @missing_repos = missing_repos
      @org_secret_repos = org_secret_repos
      @files = files
      @variables = variables
      @variable_sets = []
      @default_branch = default_branch
      @ruleset_refs = ruleset_refs
      @app_repos = app_repos
      @repo_secrets = repo_secrets
      @secret_sets = []
      @secrets = secrets
      @secrets_ok = secrets_ok
      @bulk_ok = bulk_ok
      @databases = databases
      @create_out = create_out
      @rulesets = rulesets
      @branches = branches
      @installations = installations
      @installations_ok = installations_ok
      @calls = []
      @stdins = []
    end

    def run(*command, chdir: nil, stdin: nil, env: nil)
      @calls << command
      case command
      in ["npx", "wrangler", "secret", "list", "--format", "json", "--env", _]
        Result.new(out: JSON.generate(@secrets.map { |name| { "name" => name, "type" => "secret_text" } }), err: @secrets_ok ? "" : "Worker not found\nmore", ok: @secrets_ok)
      in ["gh", "variable", "list", "-R", repo, "--json", "name,value"] then Result.new(out: JSON.generate(@variables.fetch(repo, {}).map { |n, v| { name: n, value: v } }), err: "", ok: true)
      in ["gh", "variable", "set", name, "-R", repo, "--body", value]
        @variable_sets << [repo, name, value]
        Result.new(out: "", err: "", ok: true)
      in ["npm", "install", *] then Result.new(out: "", err: "", ok: true)
      in ["npm", "run", /\Adeploy:/]
        Result.new(out: "", err: "", ok: true)
      in ["npx", "wrangler", "secret", "bulk", "--env", _]
        @stdins << stdin
        Result.new(out: "", err: @bulk_ok ? "" : "boom #{stdin[/:"(.*?)"/, 1]}", ok: @bulk_ok)
      in ["npx", "wrangler", "d1", "list", "--json"] then Result.new(out: JSON.generate(@databases), err: "", ok: true)
      in ["npx", "wrangler", "d1", "create", _] then Result.new(out: @create_out, err: "", ok: true)
      in ["gh", "api", %r{\Aorgs/.+/installations\z}, "--paginate", "--jq", _]
        Result.new(out: @installations.map { |i| JSON.generate(i) }.join("\n"), err: @installations_ok ? "" : "gh: Must be an org owner (HTTP 403)", ok: @installations_ok)
      in ["gh", "api", %r{\Auser/installations/\d+/repositories\z}, "--paginate", "--jq", _]
        Result.new(out: (@app_repos || []).join("\n"), err: @app_repos ? "" : "gh: needs a GitHub App user token (HTTP 403)", ok: !@app_repos.nil?)
      in ["gh", "api", %r{\Arepos/[^/]+/[^/]+\z}, "--jq", ".id"] then Result.new(out: "42\n", err: "", ok: true)
      in ["npm", "run", "--silent", "generate-key"] then Result.new(out: %({"kty":"EC"}\n), err: "", ok: true)
      in ["gh", "api", %r{\Arepos/[^/]+/[^/]+\z} => path, "--jq", ".full_name"]
        there = !@missing_repos.include?(path.delete_prefix("repos/"))
        Result.new(out: "", err: there ? "" : "gh: Not Found (HTTP 404)", ok: there)
      in ["gh", "api", %r{\Aorgs/.+/actions/secrets/\w+\z}, "--jq", _] then Result.new(out: @org_secret_repos ? "selected\n" : "all\n", err: "", ok: true)
      in ["gh", "api", %r{\Aorgs/.+/actions/secrets/\w+/repositories\z}, *] then Result.new(out: @org_secret_repos.join("\n"), err: "", ok: true)
      in ["gh", "api", "-X", "PUT", %r{\Aorgs/.+/actions/secrets/\w+/repositories/\d+\z}] | ["gh", "api", "-X", "POST", %r{\Aorgs/.+/repos\z}, *] then Result.new(out: "", err: "", ok: true)
      in ["gh", "secret", "list", "-R", repo, "--env", env, "--json", "name", "--jq", _] then Result.new(out: @repo_secrets.fetch("#{repo}@#{env}", []).join("\n"), err: "", ok: true)
      in ["gh", "secret", "set", name, "-R", repo, "--env", env]
        @stdins << stdin
        @secret_sets << ["#{repo}@#{env}", name]
        Result.new(out: "", err: "", ok: true)
      in ["gh", "secret", "list", "-R", repo, "--json", "name", "--jq", _] then Result.new(out: @repo_secrets.fetch(repo, []).join("\n"), err: "", ok: true)
      in ["gh", "secret", "set", name, "-R", repo]
        @stdins << stdin
        @secret_sets << [repo, name]
        Result.new(out: "", err: "", ok: true)
      in ["gh", "api", "-X", "PUT", _] then Result.new(out: "", err: "", ok: true)
      in ["gh", "api", "--paginate", %r{\Arepos/(.+)/rulesets\z}, "--jq", _]
        Result.new(out: @rulesets.fetch($1, []).each_with_index.map { |name, i| "#{i + 1}\t#{name}" }.join("\n"), err: "", ok: true)
      in ["gh", "api", %r{\Arepos/(.+)/rulesets/(\d+)\z}, "--jq", _]
        name = @rulesets.fetch($1).fetch($2.to_i - 1)
        Result.new(out: @ruleset_refs.fetch(name, name.start_with?("dev ") ? "refs/heads/dev" : "refs/heads/main"), err: "", ok: true)
      in ["gh", "api", %r{\Arepos/[^/]+/[^/]+\z}, "--jq", ".default_branch"] then Result.new(out: "#{@default_branch}\n", err: "", ok: true)
      in ["gh", "api", "-X", "PUT", _, "--input", "-"]
        @stdins << stdin
        Result.new(out: "{}", err: "", ok: true)
      in ["gh", "api", "-X", "PATCH", *] then Result.new(out: "{}", err: "", ok: true)
      in ["gh", "api", %r{\Arepos/(.+)/branches/(.+)\z}, "--jq", ".name"]
        there = @branches.include?("#{$1}:#{$2}")
        Result.new(out: there ? "#{$2}\n" : "", err: there ? "" : "gh: Not Found (HTTP 404)", ok: there)
      in ["gh", "api", %r{\Arepos/.+/git/ref/heads/main\z}, "--jq", ".object.sha"] then Result.new(out: "abc123\n", err: "", ok: true)
      in ["gh", "api", %r{\Arepos/(.+)/contents/(.+)\z} => path, "--jq", ".sha"]
        there = @files.include?(path.delete_prefix("repos/"))
        Result.new(out: there ? "sha\n" : "", err: there ? "" : "gh: Not Found (HTTP 404)", ok: there)
      in ["gh", "api", repo_path, "--jq", _] then Result.new(out: @rulesets.fetch(repo_path[%r{repos/(.+)/rulesets}, 1], []).join("\n"), err: "", ok: true)
      in ["gh", "api", "-X", "POST", *] then Result.new(out: "{}", err: "", ok: true)
      end
    end
  end

  def setup
    @config = Infra::Config.load
    @root = Dir.mktmpdir
    Fixture.build(@config, @root)
    Fixture.write(@root, "id/wrangler.toml", File.read(File.join(@root, "id/wrangler.toml")).sub(%(database_name = "schnackenburg-id-dev"\n), %(database_name = "schnackenburg-id-dev"\ndatabase_id = "old"\n)))
  end

  def teardown = FileUtils.remove_entry(@root)

  def everything(env)
    projects = @config.app_names.filter_map { |app| @config.name(app, :pages, env) }
    domains = projects.to_h { |project| [project, @config.app_names.filter_map { |app| @config.host(app, env) if @config.name(app, :pages, env) == project }] }
    [domains, { "schnackenburg-id-#{env}" => UUID }]
  end

  def plan(env, http: FakeHttp.new, runner: FakeRunner.new, cloudflare: true, dns: nil, s3: nil, brevo: nil, dns_visible: ->(*) { true }, github_app: ->(*) { raise "no app asked" }, credentials: {})
    client = Infra::Cloudflare.new(account_id: "acc", token: "t", http: http) if cloudflare
    dnsimple = Infra::DNSimple.new(account_id: "1", token: "t", zone: "schnackenburg.de", http: dns) if dns
    Infra::Plan.new(@config, @root, env, cloudflare: client, github: Infra::GitHub.new(runner), dnsimple: dnsimple, brevo: brevo, s3: s3 || ->(settings) { FakeS3.new(settings) }, credentials: { "CLOUDFLARE_API_TOKEN" => "tok", "CLOUDFLARE_ACCOUNT_ID" => "acc", "DEPLOY_APP_ID" => "7", "DEPLOY_APP_PRIVATE_KEY" => "pem" }.merge(credentials), runner: runner, dns_visible: dns_visible, sleeper: ->(_) {}, wait_every: 1, github_app: github_app, steps: Infra::Steps.new(@shown = StringIO.new, tty: false)).build
  end

  def statuses(plan, kind) = plan.items.select { |i| i.kind == kind }.to_h { |i| [i.title, i.status] }

  def test_everything_missing_is_planned_as_create
    plan = plan("dev")
    assert_equal [:create], statuses(plan, "pages").values.uniq
    assert_equal 6, statuses(plan, "pages").size
    assert_includes statuses(plan, "pages").keys, "schnackenburg-editor-dev"
    assert_equal({ "id.dev.schnackenburg.de at schnackenburg-id-dev" => :create }, statuses(plan, "domain").slice("id.dev.schnackenburg.de at schnackenburg-id-dev"))
    assert_equal [:create], statuses(plan, "ruleset").values.uniq
    assert_equal({ "schnackenburg-id-dev" => :create }, statuses(plan, "d1"))
  end

  def test_what_is_there_is_ok_and_a_wrong_database_id_is_synced
    domains, = everything("dev")
    all_rulesets = @config.app_names.to_h { |a| ["hallo-schnackenburg/#{a}", ["main requires test", "dev requires test", "main requires from-staging"]] }
    runner = FakeRunner.new(databases: [{ "uuid" => UUID, "name" => "schnackenburg-id-dev" }], rulesets: all_rulesets, branches: %w[id:dev id:staging editor:dev editor:staging].map { |b| "hallo-schnackenburg/#{b}" })
    plan = plan("dev", http: FakeHttp.new(domains), runner: runner)
    assert_equal [:ok], (statuses(plan, "pages").values + statuses(plan, "domain").values + statuses(plan, "ruleset").values + statuses(plan, "branch").values).uniq - []
    assert_equal({ "schnackenburg-id-dev" => :sync }, statuses(plan, "d1"))
  end

  def test_only_apply_changes_things_and_in_order
    http = FakeHttp.new
    runner = FakeRunner.new
    plan = plan("dev", http: http, runner: runner)
    assert_equal ["GET"], http.calls.map(&:first).uniq
    refute(runner.calls.any? { |c| c.include?("create") || c.include?("POST") })
    done, failed, = plan.apply
    assert_nil failed
    assert_equal plan.pending, done
    assert_includes http.calls.map { |c| c[0..1] }, ["POST", "/pages/projects"]
    assert_includes http.calls, ["POST", "/pages/projects/schnackenburg-calendar-dev/domains", { "name" => "kalender.dev.schnackenburg.de" }]
    assert(http.calls.index { |c| c[1] == "/pages/projects" && c[0] == "POST" } < http.calls.index { |c| c[1].end_with?("/domains") && c[0] == "POST" })
    assert_includes runner.calls, ["npx", "wrangler", "d1", "create", "schnackenburg-id-dev"]
    assert_includes File.read(File.join(@root, "id/wrangler.toml")), %(database_id = "#{UUID}")
    assert(runner.calls.any? { |c| c[0..3] == ["gh", "api", "-X", "POST"] })
  end

  def test_apply_stops_at_the_first_failure
    runner = FakeRunner.new(create_out: "no id here")
    plan = plan("dev", runner: runner)
    done, failed, error = plan.apply
    assert_equal "schnackenburg-id-dev", failed.title
    assert_match(/no database_id/, error.message)
    refute_includes done, failed
  end

  def test_without_a_token_the_pages_part_is_manual
    plan = plan("dev", cloudflare: false)
    assert_equal({ "Pages projects" => :manual }, statuses(plan, "pages"))
    assert_empty statuses(plan, "domain")
  end

  def test_the_dns_records_and_the_bucket_are_listed_with_their_values
    plan = plan("production")
    dns = plan.items.select { |i| i.kind == "dns" }.map(&:detail)
    assert_includes dns, "at DNSimple, zone schnackenburg.de: kalender  CNAME  schnackenburg-calendar-production.pages.dev (DNSIMPLE_ACCOUNT_ID and DNSIMPLE_API_TOKEN are not set)"
    assert_includes dns, "at DNSimple, zone schnackenburg.de: editor  CNAME  schnackenburg-editor-production.pages.dev (DNSIMPLE_ACCOUNT_ID and DNSIMPLE_API_TOKEN are not set)"
    assert_includes plan.items.find { |i| i.kind == "bucket" }.detail, "schnackenburg-database-production"
  end

  # DNSimple: answers the records it is given (name => content), records the calls.
  class FakeDns
    attr_reader :calls

    def initialize(records = {}, others: {})
      @records = records
      @others = others
      @calls = []
    end

    def call(method, url, _headers, body)
      @calls << [method, url.sub("https://api.dnsimple.com/v2/1/zones/schnackenburg.de", ""), body && JSON.parse(body)]
      return [201, JSON.generate(data: {})] if method == "POST"
      return [200, JSON.generate(data: {})] if method == "PATCH"

      name = URI.decode_www_form_component(url[/name=([^&]*)/, 1])
      return [200, JSON.generate(data: @others.fetch(name, []).map { |r| r.merge("name" => name) }, pagination: {})] unless url.include?("type=CNAME")

      data = @records.key?(name) ? [{ "id" => 77, "name" => name, "type" => "CNAME", "content" => "#{@records[name]}." }] : []
      [200, JSON.generate(data: data, pagination: {})]
    end
  end

  def test_a_cname_that_points_to_another_pages_address_is_pointed_to_the_right_one
    dns = FakeDns.new({ "kalender.dev" => "old-calendar-name.pages.dev" })
    plan = plan("dev", dns: dns)
    item = plan.items.find { |i| i.title == "CNAME kalender.dev" }
    assert_equal :sync, item.status
    assert_includes item.detail, "points to old-calendar-name.pages.dev, will point to schnackenburg-calendar-dev.pages.dev"
    assert_includes item.commands.first, "records/77"
    item.action.call
    assert_includes dns.calls, ["PATCH", "/records/77", { "content" => "schnackenburg-calendar-dev.pages.dev" }]
  end

  def test_a_record_of_another_type_on_the_name_is_a_conflict_left_to_a_person
    dns = FakeDns.new({}, others: { "fotos.dev" => [{ "id" => 92_872_457, "type" => "TXT", "content" => "v=verify abc" }] })
    plan = plan("dev", dns: dns)
    item = plan.items.find { |i| i.title == "CNAME fotos.dev" }
    assert_equal :manual, item.status
    assert_includes item.detail, %(TXT record (DNSimple id 92872457) "v=verify abc")
    assert_includes item.detail, "cannot exist next to it"
    assert_equal :create, statuses(plan, "dns")["CNAME news.dev"]
  end

  def test_missing_cnames_are_created_matching_ones_are_ok_and_other_targets_are_left_to_a_person
    dns = FakeDns.new({ "kalender.dev" => "schnackenburg-calendar-dev.pages.dev", "news.dev" => "elsewhere.example.org" })
    plan = plan("dev", dns: dns)
    assert_equal :ok, statuses(plan, "dns")["CNAME kalender.dev"]
    assert_equal :manual, statuses(plan, "dns")["CNAME news.dev"]
    assert_includes plan.items.find { |i| i.title == "CNAME news.dev" }.detail, "points to elsewhere.example.org"
    assert_equal :create, statuses(plan, "dns")["CNAME fotos.dev"]
    plan.apply
    assert_includes dns.calls, ["POST", "/records", { "name" => "fotos.dev", "type" => "CNAME", "content" => "schnackenburg-photos-dev.pages.dev", "ttl" => 3600 }]
    assert_equal 1, dns.calls.count { |c| c[2] && c[2]["name"] == "fotos.dev" }
    refute(dns.calls.any? { |c| c[2] && c[2]["name"] == "news.dev" })
  end

  # The bucket at Hetzner: answers the status it is given; records what it is asked to do.
  class FakeS3
    @all = []
    class << self
      attr_reader :all
    end
    attr_reader :settings, :calls

    def initialize(settings, status: 404, cors: 200, cors_set: false, public: true)
      @settings = settings
      @cors_set = cors_set
      @public = public
      @status = status
      @cors = cors
      @calls = []
      self.class.all << self
    end

    def bucket_status = @status

    def cors_matches?(_origins) = @cors_set

    def public? = @public

    def publish
      @calls << [:publish]
      200
    end

    def create_bucket
      @calls << [:create_bucket]
      200
    end

    def put_cors(origins)
      @calls << [:put_cors, origins]
      [@cors, "with max age"]
    end
  end

  def write_keys(text)
    FileUtils.mkdir_p(File.join(@root, "editor/server/.secrets"))
    File.write(File.join(@root, "editor/server/.secrets/dev"), text)
  end

  # Brevo with one domain (or none): answers what GET gives, records the calls.
  def brevo(domain: nil, created: nil)
    calls = []
    http = lambda do |method, url, _headers, body|
      path = url.sub("https://api.brevo.com/v3", "")
      calls << [method, path, body && JSON.parse(body)]
      case [method, path]
      in ["GET", _] then domain ? [200, JSON.generate(domain)] : [404, "{}"]
      in ["POST", "/senders/domains"] then [201, JSON.generate(created || {})]
      else [200, "{}"]
      end
    end
    [Infra::Brevo.new(api_key: "k", http: http), calls]
  end

  MAIL_RECORDS = {
    "brevo_code" => { "host_name" => "mail", "type" => "TXT", "value" => "brevo-code:abc" },
    "dkim1Record" => { "host_name" => "brevo1._domainkey.mail", "type" => "CNAME", "value" => "b1.mail-example.dkim.brevo.com" },
    "dmarc_record" => { "host_name" => "_dmarc.mail", "type" => "TXT", "value" => "v=DMARC1; p=none" }
  }.freeze


  def test_the_mail_domain_is_left_to_a_person_without_a_brevo_key
    item = plan("dev").items.find { |i| i.kind == "mail" }
    assert_equal :manual, item.status
    assert_includes item.detail, "BREVO_INFRA_API_KEY"
  end

  def test_the_mail_domain_belongs_to_the_first_environment_only
    assert_empty plan("production").items.select { |i| i.kind == "mail" }
  end

  def test_a_missing_mail_domain_is_added_with_the_records_brevo_names
    client, calls = brevo(created: { "dns_records" => { "brevo_code" => { "host_name" => "@", "type" => "TXT", "value" => "brevo-code:abc" },
                                                        "dkim1Record" => { "host_name" => "brevo1._domainkey", "type" => "CNAME", "value" => "b1.x" } } })
    dns = FakeDns.new
    plan = plan("dev", dns: dns, brevo: client)
    item = plan.items.find { |i| i.kind == "mail" }
    assert_equal :create, item.status
    item.action.call
    assert_includes calls, ["POST", "/senders/domains", { "name" => "mail.schnackenburg.de" }]
    posts = dns.calls.select { |c| c[0] == "POST" }.map { |c| c[2] }
    assert_includes posts, { "name" => "mail", "type" => "TXT", "content" => "brevo-code:abc", "ttl" => 3600 }
    assert_includes posts, { "name" => "brevo1._domainkey.mail", "type" => "CNAME", "content" => "b1.x", "ttl" => 3600 }
  end

  def test_the_records_of_an_existing_mail_domain_are_checked_and_missing_ones_made
    client, = brevo(domain: { "authenticated" => false, "dns_records" => MAIL_RECORDS })
    dns = FakeDns.new({ "brevo1._domainkey.mail" => "b1.mail-example.dkim.brevo.com" }, others: { "mail" => [{ "id" => 1, "type" => "TXT", "content" => "\"brevo-code:abc\"" }] })
    plan = plan("dev", dns: dns, brevo: client)
    assert_equal :ok, statuses(plan, "dns")["TXT mail"]
    assert_equal :ok, statuses(plan, "dns")["CNAME brevo1._domainkey.mail"]
    assert_equal :create, statuses(plan, "dns")["TXT _dmarc.mail"]
    assert_equal :wait, plan.items.find { |i| i.kind == "mail" }.status
  end

  def test_an_authenticated_mail_domain_is_ok
    client, = brevo(domain: { "authenticated" => true, "dns_records" => MAIL_RECORDS })
    dns = FakeDns.new({ "brevo1._domainkey.mail" => "b1.mail-example.dkim.brevo.com" }, others: { "mail" => [{ "id" => 1, "type" => "TXT", "content" => "brevo-code:abc" }], "_dmarc.mail" => [{ "id" => 2, "type" => "TXT", "content" => "v=DMARC1; p=none" }] })
    plan = plan("dev", dns: dns, brevo: client)
    assert_equal :ok, plan.items.find { |i| i.kind == "mail" }.status
    assert_equal [:ok], statuses(plan, "dns").select { |t, _| t.include?("mail") }.values.uniq
  end

  def test_a_cname_next_to_another_record_is_left_to_a_person
    client, = brevo(domain: { "authenticated" => false, "dns_records" => MAIL_RECORDS })
    dns = FakeDns.new({}, others: { "brevo1._domainkey.mail" => [{ "id" => 7, "type" => "TXT", "content" => "old" }] })
    item = plan("dev", dns: dns, brevo: client).items.find { |i| i.title == "CNAME brevo1._domainkey.mail" }
    assert_equal :manual, item.status
    assert_includes item.detail, "TXT record (DNSimple id 7)"
  end

  def test_a_refusal_of_the_authentication_is_a_sentence_on_what_is_awaited
    http = lambda do |method, _url, _h, _b|
      method == "GET" ? [200, JSON.generate("authenticated" => false, "dns_records" => {})] : [400, JSON.generate("message" => "DKIM mismatch")]
    end
    item = plan("dev", dns: FakeDns.new, brevo: Infra::Brevo.new(api_key: "k", http: http)).items.find { |i| i.kind == "mail" }
    assert_equal :wait, item.status
    assert_includes item.ready.call, "DKIM mismatch"
  end

  def test_apply_waits_for_the_dns_and_for_brevo_and_says_what_it_awaits
    refusals = 2
    http = lambda do |method, url, _h, _b|
      if method == "GET" then [200, JSON.generate("authenticated" => false, "dns_records" => MAIL_RECORDS)]
      elsif url.end_with?("/authenticate") && (refusals -= 1) >= 0 then [400, JSON.generate("message" => "not yet")]
      else [200, "{}"]
      end
    end
    asked = 0
    visible = ->(*) { (asked += 1) > 4 }
    dns = FakeDns.new({ "brevo1._domainkey.mail" => "b1.mail-example.dkim.brevo.com" }, others: { "mail" => [{ "id" => 1, "type" => "TXT", "content" => "brevo-code:abc" }], "_dmarc.mail" => [{ "id" => 2, "type" => "TXT", "content" => "v=DMARC1; p=none" }] })
    plan = plan("dev", dns: dns, brevo: Infra::Brevo.new(api_key: "k", http: http), dns_visible: visible)
    rounds = []
    done, failed, = plan.apply(waiting: ->(awaited, every) { rounds << [awaited.values, every] })
    assert_nil failed
    assert_equal "mail", done.last.kind
    assert_operator rounds.size, :>=, 3
    assert(rounds.first.first.first.start_with?("not public yet"))
    assert(rounds.last.first.first.include?("not yet"))
    assert_equal 1, rounds.first.last
  end

  def test_apply_waits_for_several_checks_together_and_leaves_a_failure_to_the_caller
    plan = plan("dev", dns: FakeDns.new, brevo: brevo(domain: { "authenticated" => true, "dns_records" => {} }).first)
    ticks = 0
    plan.items << Infra::Plan::Item.new(kind: "x", status: :wait, title: "one", commands: [], ready: -> { (ticks += 1) < 3 ? "later" : nil })
    plan.items << Infra::Plan::Item.new(kind: "y", status: :wait, title: "two", commands: [], ready: -> { nil })
    seen = []
    done, failed, = plan.apply(waiting: ->(awaited, _) { seen << awaited.keys.map(&:title) })
    assert_nil failed
    assert_equal [%w[one], %w[one]], seen
    assert_equal ["… x one", "✓ x one is in place"], @shown.string.lines.map(&:chomp).grep(/ x one/)
    assert_equal %w[one two], done.map(&:title).select { |t| %w[one two].include?(t) }.sort

    plan.items << Infra::Plan::Item.new(kind: "z", status: :wait, title: "boom", commands: [], ready: -> { raise "broken" })
    _, failed, error = plan.apply
    assert_equal "boom", failed.title
    assert_equal "broken", error.message
  end

  def test_the_backup_needs_the_scaleway_keys_first
    plan = plan("dev")
    assert_equal({ "schnackenburg-backup-dev" => :manual }, statuses(plan, "backup"))
  end

  def test_the_backup_gets_its_bucket_and_the_secrets_of_infra
    Fixture.write(@root, "editor/server/.secrets/dev", "S3_ACCESS_KEY_ID=hk\nS3_SECRET_ACCESS_KEY=hs\n")
    runner = FakeRunner.new(repo_secrets: { "hallo-schnackenburg/infra" => %w[CLOUDFLARE_API_TOKEN] })
    stores = []
    s3 = ->(settings) { FakeS3.new(settings).tap { |store| stores << store } }
    plan = plan("dev", runner: runner, s3: s3, credentials: { "SCW_ACCESS_KEY" => "sk", "SCW_SECRET_KEY" => "ss" })
    backup = statuses(plan, "backup")
    assert_equal :create, backup.fetch("schnackenburg-backup-dev")
    assert_equal :ok, backup.fetch("hallo-schnackenburg/infra: CLOUDFLARE_API_TOKEN")
    assert_equal :create, backup.fetch("hallo-schnackenburg/infra (dev): S3_SECRET_ACCESS_KEY")
    scaleway = stores.find { |store| store.settings[:bucket] == "schnackenburg-backup-dev" }
    assert_equal({ endpoint: "https://s3.fr-par.scw.cloud", region: "fr-par", bucket: "schnackenburg-backup-dev", access_key_id: "sk", secret_access_key: "ss" }, scaleway.settings)
    plan.items.select { |item| item.kind == "backup" && item.status == :create }.each { |item| item.action.call }
    assert_equal [[:create_bucket]], scaleway.calls
    sets = runner.secret_sets.select { |repo, _| repo.include?("infra") }
    assert_equal [["hallo-schnackenburg/infra", "SCW_ACCESS_KEY"], ["hallo-schnackenburg/infra", "SCW_SECRET_KEY"], ["hallo-schnackenburg/infra", "CLOUDFLARE_ACCOUNT_ID"],
                  ["hallo-schnackenburg/infra@dev", "S3_ACCESS_KEY_ID"], ["hallo-schnackenburg/infra@dev", "S3_SECRET_ACCESS_KEY"]], sets
    assert_includes runner.calls, ["gh", "api", "-X", "PUT", "repos/hallo-schnackenburg/infra/environments/dev"]
  end

  def test_the_end_to_end_tests_get_their_secrets_in_the_environment_test_and_nothing_else_has_the_test_sign_in
    with_secret_files("test", id: "TEST_LOGIN_PASSWORD=abc123\n")
    Fixture.write(@root, "editor/api/.secrets/test", "UPLOAD_LINK_SECRET=link456\n")
    repo = "hallo-schnackenburg/infra"
    runner = FakeRunner.new(repo_secrets: { repo => %w[CLOUDFLARE_API_TOKEN DEPLOY_APP_ID] })
    plan = plan("test", runner: runner)
    assert_equal({ "#{repo} (test): TEST_LOGIN_PASSWORD" => :create, "#{repo} (test): UPLOAD_LINK_SECRET" => :create,
                   "#{repo}: DEPLOY_APP_ID" => :ok, "#{repo}: DEPLOY_APP_PRIVATE_KEY" => :create }, statuses(plan, "e2e"))
    plan.items.select { |item| item.kind == "e2e" && item.status == :create }.each { |item| item.action.call }
    assert_equal [["#{repo}@test", "TEST_LOGIN_PASSWORD"], ["#{repo}@test", "UPLOAD_LINK_SECRET"], [repo, "DEPLOY_APP_PRIVATE_KEY"]], runner.secret_sets
    assert_equal %w[abc123 link456 pem], runner.stdins.first(3)

    there = FakeRunner.new(repo_secrets: { "#{repo}@test" => %w[TEST_LOGIN_PASSWORD UPLOAD_LINK_SECRET], repo => %w[DEPLOY_APP_ID DEPLOY_APP_PRIVATE_KEY] })
    assert_equal [:ok], statuses(plan("test", runner: there), "e2e").values.uniq
    %w[dev production].each do |env|
      assert_equal({}, statuses(plan(env), "e2e"))
      refute_includes @config.secrets("id", env), "TEST_LOGIN_PASSWORD"
    end
    assert_includes @config.secrets("id", "test"), "TEST_LOGIN_PASSWORD"
  end

  def test_a_data_repository_is_made_and_may_use_the_secrets_of_the_organization
    runner = FakeRunner.new(missing_repos: ["hallo-schnackenburg/database-test"], org_secret_repos: %w[database-dev])
    plan = plan("test", runner: runner)
    assert_equal [:create], statuses(plan, "data").values.uniq
    assert_equal 5, statuses(plan, "data").size
    plan.items.select { |item| item.kind == "data" }.each { |item| item.action.call }
    assert(runner.calls.any? { |c| c[0..4] == ["gh", "api", "-X", "POST", "orgs/hallo-schnackenburg/repos"] && c.include?("name=database-test") && c.none?("private=true") })
    assert_includes runner.calls, ["gh", "api", "-X", "PUT", "orgs/hallo-schnackenburg/actions/secrets/DISPATCH_APP_ID/repositories/42"]
    assert_equal [:ok], statuses(plan("dev", runner: FakeRunner.new(org_secret_repos: %w[database-dev])), "data").values.uniq
    assert_equal [:ok], statuses(plan("dev"), "data").values.uniq # secrets for all repositories
  end

  def test_what_nobody_watches_has_no_backup
    assert_equal({}, statuses(plan("test"), "backup"))
    refute_empty statuses(plan("dev"), "backup")
    assert_equal %w[dev staging production], @config.watched_env_names
  end

  def test_the_signing_key_of_id_is_made_as_id_makes_it
    runner = FakeRunner.new(secrets: FakeRunner::ALL_SECRETS - %w[JWT_PRIVATE_KEY])
    item = plan("test", runner: runner).items.find { |i| i.kind == "secret" && i.title == "schnackenburg-id-worker-test" }
    FileUtils.mkdir_p(File.join(@root, "id/.secrets"))
    item.action.call
    assert_includes File.read(File.join(@root, "id/.secrets/test")), %(JWT_PRIVATE_KEY={"kty":"EC"})
    assert_equal({ "JWT_PRIVATE_KEY" => %({"kty":"EC"}) }, JSON.parse(runner.stdins.last))
  end

  def with_secret_files(env, editor: nil, id: nil)
    Fixture.write(@root, "editor/server/.secrets/#{env}", editor) if editor
    Fixture.write(@root, "id/.secrets/#{env}", id) if id
  end

  def test_secrets_the_workers_have_are_ok
    items = plan("dev").items.select { |i| i.kind == "secret" }
    assert_equal %w[schnackenburg-editor-worker-dev schnackenburg-id-worker-dev schnackenburg-api-worker-dev].sort, items.map(&:title).sort
    assert(items.all? { |i| i.status == :ok })
  end

  def test_missing_secrets_are_uploaded_from_the_file_and_the_values_go_in_by_stdin
    with_secret_files("dev", id: "JWT_PRIVATE_KEY='{\"k\":1}'\nBREVO_API_KEY=brevo-value\n")
    runner = FakeRunner.new(secrets: FakeRunner::ALL_SECRETS - %w[BREVO_API_KEY JWT_PRIVATE_KEY])
    item = plan("dev", runner: runner).items.find { |i| i.kind == "secret" && i.title == "schnackenburg-id-worker-dev" }
    assert_equal :create, item.status
    assert_includes item.detail, "JWT_PRIVATE_KEY, BREVO_API_KEY"
    refute_includes item.detail, "brevo-value"
    item.action.call
    assert_equal({ "JWT_PRIVATE_KEY" => '{"k":1}', "BREVO_API_KEY" => "brevo-value" }, JSON.parse(runner.stdins.last))
    refute(runner.calls.flatten.any? { |part| part.include?("brevo-value") })
  end

  def bare_plan(**options)
    Infra::Plan.new(@config, @root, "dev", runner: FakeRunner.new, sleeper: ->(_) {}, wait_every: 1, **options)
  end

  def with_items(plan, *specs)
    items = specs.map do |group, title, action|
      Infra::Plan::Item.new(kind: "x", status: :create, title: title, commands: [], action: action, group: group)
    end
    plan.instance_variable_set(:@items, items)
    items
  end

  def test_groups_that_do_not_wait_for_each_other_run_at_the_same_time
    gate = Queue.new
    plan = bare_plan
    # each action waits for the other one: sequential execution would never finish
    with_items(plan, [:d1, "a", -> { gate << 1; Timeout.timeout(5) { gate.pop } }], [:rulesets, "b", -> { gate << 1; Timeout.timeout(5) { gate.pop } }])
    done, failed, = plan.apply
    assert_nil failed
    assert_equal %w[a b], done.map(&:title)
  end

  def test_a_failure_stops_its_group_and_what_waits_for_it_but_not_the_others
    ran = Queue.new
    plan = bare_plan
    with_items(plan, [:pages, "first", -> { raise "boom" }], [:pages, "second", -> { ran << "second" }], [:dns, "needs pages", -> { ran << "dns" }],
               [:d1, "independent", -> { ran << "d1" }])
    done, failed, error = plan.apply
    assert_equal ["independent"], done.map(&:title)
    assert_equal "first", failed.title
    assert_equal "boom", error.message
    assert_equal ["first"], plan.failures.map { |item, _| item.title }
    assert_equal ["second", "needs pages"], plan.skipped.map(&:title)
    assert_equal ["d1"], [].tap { |list| list << ran.pop until ran.empty? }
  end

  def test_the_items_of_one_group_run_in_order
    order = []
    plan = bare_plan
    with_items(plan, [:d1, "one", -> { order << 1 }], [:d1, "two", -> { order << 2 }], [:d1, "three", -> { order << 3 }])
    plan.apply
    assert_equal [1, 2, 3], order
  end

  def test_only_limits_the_plan_to_the_apps_asked_for_and_leaves_out_what_belongs_to_no_app
    client = Infra::Cloudflare.new(account_id: "acc", token: "t", http: FakeHttp.new)
    plan = bare_plan(cloudflare: client, github: Infra::GitHub.new(FakeRunner.new), s3: ->(settings) { FakeS3.new(settings) }, only: ["news"]).build
    assert_equal ["schnackenburg-news-dev"], plan.items.select { |i| i.kind == "pages" }.map(&:title)
    assert_empty plan.items.select { |i| %w[bucket app mail].include?(i.kind) }
  end

  def test_random_secrets_are_made_kept_in_the_file_and_uploaded
    with_secret_files("dev", editor: "OTHER=1\n")
    runner = FakeRunner.new(secrets: FakeRunner::ALL_SECRETS - %w[SESSION_SECRET UPLOAD_LINK_SECRET])
    item = plan("dev", runner: runner).items.find { |i| i.kind == "secret" && i.title == "schnackenburg-editor-worker-dev" }
    assert_equal :create, item.status
    assert_includes item.detail, "generates SESSION_SECRET, UPLOAD_LINK_SECRET"
    item.action.call
    uploaded = JSON.parse(runner.stdins.last)
    assert_equal %w[SESSION_SECRET UPLOAD_LINK_SECRET], uploaded.keys
    assert(uploaded.values.all? { |value| value.match?(/\A\h{64}\z/) })
    file = File.read(File.join(@root, "editor/server/.secrets/dev"))
    uploaded.each { |key, value| assert_includes file, "#{key}=#{value}" }
  end

  def test_a_generated_secret_has_the_same_value_in_both_workers_of_the_editor
    with_secret_files("dev", editor: "OTHER=1\n")
    Fixture.write(@root, "editor/api/.secrets/dev", "OTHER=1\n")
    runner = FakeRunner.new(secrets: FakeRunner::ALL_SECRETS - %w[SESSION_SECRET UPLOAD_LINK_SECRET])
    items = plan("dev", runner: runner).items.select { |i| i.kind == "secret" && i.status == :create }
    assert_equal %w[schnackenburg-api-worker-dev schnackenburg-editor-worker-dev], items.map(&:title).sort
    items.each { |item| item.action.call }
    editor, api = runner.stdins.last(2).map { |text| JSON.parse(text) }
    assert_equal %w[UPLOAD_LINK_SECRET], api.keys
    assert_equal editor["UPLOAD_LINK_SECRET"], api["UPLOAD_LINK_SECRET"]
    assert_includes File.read(File.join(@root, "editor/api/.secrets/dev")), "UPLOAD_LINK_SECRET=#{editor['UPLOAD_LINK_SECRET']}"
  end

  def test_the_cloudflare_credentials_are_set_as_actions_secrets_of_every_repository_that_deploys
    runner = FakeRunner.new(repo_secrets: { "hallo-schnackenburg/id" => %w[CLOUDFLARE_API_TOKEN] })
    items = plan("dev", runner: runner).items.select { |i| i.kind == "repo_secret" }
    assert_equal :ok, items.find { |i| i.title == "hallo-schnackenburg/id: CLOUDFLARE_API_TOKEN" }.status
    assert_equal :create, items.find { |i| i.title == "hallo-schnackenburg/id: CLOUDFLARE_ACCOUNT_ID" }.status
    assert_equal %w[calendar editor id news photos website], items.map { |i| i.title[%r{/(\w+):}, 1] }.uniq.sort
    items.find { |i| i.title == "hallo-schnackenburg/editor: CLOUDFLARE_API_TOKEN" }.action.call
    assert_equal [["hallo-schnackenburg/editor", "CLOUDFLARE_API_TOKEN"]], runner.secret_sets
    assert_equal ["tok"], runner.stdins
    assert(plan("production", runner: runner).items.none? { |i| i.kind == "repo_secret" })
  end

  def test_a_secret_with_no_value_in_the_file_is_left_to_a_person_with_the_line
    with_secret_files("dev", id: "JWT_PRIVATE_KEY=abc\nBREVO_API_KEY=\n")
    runner = FakeRunner.new(secrets: FakeRunner::ALL_SECRETS - %w[BREVO_API_KEY JWT_PRIVATE_KEY])
    items = plan("dev", runner: runner).items.select { |i| i.title == "schnackenburg-id-worker-dev" && i.kind == "secret" }
    assert_equal %i[create manual], items.map(&:status)
    assert_includes items.last.detail, "BREVO_API_KEY"
    assert_includes items.last.detail, "id/.secrets/dev"
  end

  def test_the_dev_login_password_is_never_asked_for_in_production
    runner = FakeRunner.new(secrets: FakeRunner::ALL_SECRETS - %w[DEV_LOGIN_PASSWORD])
    assert(plan("production", runner: runner).items.select { |i| i.kind == "secret" }.all? { |i| i.status == :ok })
    assert(plan("dev", runner: runner).items.any? { |i| i.kind == "secret" && i.status == :manual && i.detail.include?("DEV_LOGIN_PASSWORD") })
  end

  def test_a_worker_that_does_not_exist_is_deployed_once_before_its_secrets_go_in
    with_secret_files("production", editor: "ANTHROPIC_API_KEY=a\nGITHUB_CLIENT_SECRET=b\nWEBHOOK_SECRET=e\nS3_ACCESS_KEY_ID=c\nS3_SECRET_ACCESS_KEY=d\n")
    runner = FakeRunner.new(secrets_ok: false)
    items = plan("production", runner: runner).items.select { |i| i.title == "schnackenburg-editor-worker-production" }
    deploy = items.first
    assert_equal ["worker", :create], [deploy.kind, deploy.status]
    assert_includes deploy.detail, "npm run deploy:production"
    assert_equal :create, items.last.status
    deploy.action.call
    assert_includes runner.calls, %w[npm install --no-audit --no-fund]
    assert_includes runner.calls, %w[npm run deploy:production]
  end

  def test_a_refused_upload_does_not_print_the_values
    with_secret_files("dev", id: "JWT_PRIVATE_KEY=abc\nBREVO_API_KEY=xyz\n")
    runner = FakeRunner.new(secrets: FakeRunner::ALL_SECRETS - %w[JWT_PRIVATE_KEY], bulk_ok: false)
    item = plan("dev", runner: runner).items.find { |i| i.kind == "secret" && i.status == :create }
    error = assert_raises(RuntimeError) { item.action.call }
    refute_includes error.message, "abc"
    assert_includes error.message, "***"
  end

  def test_the_bucket_is_made_only_when_the_keys_are_there
    assert_equal :manual, statuses(plan("dev"), "bucket").values.first
    write_keys("S3_ACCESS_KEY_ID=abc\nS3_SECRET_ACCESS_KEY=\n")
    assert_equal :manual, statuses(plan("dev"), "bucket").values.first
    assert_includes plan("dev").items.find { |i| i.kind == "bucket" }.detail, ".secrets/dev"
  end

  def test_a_missing_bucket_is_made_and_gets_its_cors_rules
    write_keys("S3_ACCESS_KEY_ID=abc\nS3_SECRET_ACCESS_KEY=def\n")
    made = nil
    plan = plan("dev", s3: ->(settings) { made = FakeS3.new(settings, status: 404) })
    assert_equal :create, statuses(plan, "bucket")["schnackenburg-database-dev"]
    assert_equal({ endpoint: "https://nbg1.your-objectstorage.com", bucket: "schnackenburg-database-dev", access_key_id: "abc", secret_access_key: "def" }, made.settings)
    plan.items.find { |i| i.kind == "bucket" }.action.call
    assert_equal [[:create_bucket], [:publish], [:put_cors, ["https://editor.dev.schnackenburg.de", "https://fotos.dev.schnackenburg.de", "http://editor.schnackenburg.localhost", "http://fotos.schnackenburg.localhost", *Infra::Plan::LOCAL_PORTS]]], made.calls.map { |c| c.first(2) }.map { |c| c.size == 1 ? c : [c[0], c[1]] }
  end

  def test_an_existing_bucket_only_gets_its_cors_rules
    write_keys("S3_ACCESS_KEY_ID=abc\nS3_SECRET_ACCESS_KEY=def\n")
    made = nil
    plan = plan("dev", s3: ->(settings) { made = FakeS3.new(settings, status: 200) })
    plan.items.find { |i| i.kind == "bucket" }.action.call
    assert_equal %i[publish put_cors], made.calls.map(&:first)
  end

  def test_a_private_bucket_is_made_public
    write_keys("S3_ACCESS_KEY_ID=abc\nS3_SECRET_ACCESS_KEY=def\n")
    plan = plan("dev", s3: ->(settings) { FakeS3.new(settings, status: 200, cors_set: true, public: false) })
    assert_equal :create, statuses(plan, "bucket")["schnackenburg-database-dev"]
  end

  def test_a_bucket_with_the_right_cors_rules_is_ok
    write_keys("S3_ACCESS_KEY_ID=abc\nS3_SECRET_ACCESS_KEY=def\n")
    plan = plan("dev", s3: ->(settings) { FakeS3.new(settings, status: 200, cors_set: true) })
    assert_equal :ok, statuses(plan, "bucket")["schnackenburg-database-dev"]
  end

  def test_a_bucket_these_keys_cannot_reach_is_a_manual_item
    write_keys("S3_ACCESS_KEY_ID=abc\nS3_SECRET_ACCESS_KEY=def\n")
    plan = plan("dev", s3: ->(settings) { FakeS3.new(settings, status: 403) })
    item = plan.items.find { |i| i.kind == "bucket" }
    assert_equal :manual, item.status
    assert_includes item.detail, "403"
  end

  def test_refused_cors_rules_fail_the_apply
    write_keys("S3_ACCESS_KEY_ID=abc\nS3_SECRET_ACCESS_KEY=def\n")
    plan = plan("dev", s3: ->(settings) { FakeS3.new(settings, status: 200, cors: 400) })
    error = assert_raises(RuntimeError) { plan.items.find { |i| i.kind == "bucket" }.action.call }
    assert_includes error.message, "400"
  end

  def test_every_create_item_has_a_command_to_do_it_by_hand
    dns = FakeDns.new
    plan = plan("dev", dns: dns)
    plan.pending.each { |item| refute_empty item.commands, "#{item.kind} #{item.title}" }
    commands = plan.items.flat_map(&:commands)
    assert_includes commands, "npx wrangler pages project create schnackenburg-news-dev --production-branch main"
    assert_includes commands, "npx wrangler d1 create schnackenburg-id-dev"
    assert(commands.any? { |c| c.start_with?(%(curl -X POST "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/pages/projects/schnackenburg-news-dev/domains")) && c.include?(%({"name":"news.dev.schnackenburg.de"})) })
    assert(commands.any? { |c| c.include?("zones/schnackenburg.de/records") && c.include?(%("content":"schnackenburg-photos-dev.pages.dev")) })
    ruleset = commands.find { |c| c.start_with?("gh api -X POST repos/hallo-schnackenburg/news/rulesets") }
    assert_includes ruleset, %("context": "test")
    assert ruleset.end_with?("\nJSON")
  end

  def app_item(env, **runner_options) = plan(env, runner: FakeRunner.new(**runner_options)).items.find { |i| i.kind == "app" }

  def installation(slug, permissions: nil, events: nil)
    { "app_slug" => slug, "permissions" => permissions || { "contents" => "write", "pull_requests" => "write", "issues" => "read", "checks" => "read", "metadata" => "read" },
      "events" => events || %w[pull_request push issue_comment pull_request_review_comment check_run check_suite] }
  end

  def test_the_github_app_is_listed_with_its_addresses_when_it_is_not_installed
    item = app_item("production")
    assert_equal :manual, item.status
    assert_includes item.detail, "schnackenburg-editor-production is not installed"
    assert_includes item.detail, "Callback URL   https://editor.schnackenburg.de/api/auth/callback"
    assert_includes item.detail, "Webhook URL    https://editor.schnackenburg.de/api/hook/github"
    assert_includes app_item("dev").detail, "Callback URL   https://editor.dev.schnackenburg.de/api/auth/callback"
  end

  def test_an_installed_app_with_the_needed_permissions_and_events_is_ok
    item = app_item("dev", installations: [installation("stadtarchiv-editor-dev"), installation("schnackenburg-editor-dev", permissions: { "contents" => "write", "pull_requests" => "write", "issues" => "write", "checks" => "read", "metadata" => "read", "actions" => "read" })])
    assert_equal :ok, item.status
    assert_includes item.title, "schnackenburg-editor-dev"
  end

  def test_what_the_installation_lacks_is_named
    item = app_item("dev", installations: [installation("schnackenburg-editor-dev", permissions: { "contents" => "read", "pull_requests" => "write", "checks" => "read", "metadata" => "read" }, events: %w[push])])
    assert_equal :manual, item.status
    assert_includes item.detail, "lacking: contents: write, issues: read, event pull_request, event issue_comment, event pull_request_review_comment, event check_run, event check_suite"
  end

  def test_an_app_of_another_environment_does_not_count
    assert_equal :manual, app_item("dev", installations: [installation("schnackenburg-editor-production")]).status
  end

  def test_installations_that_cannot_be_read_leave_the_app_to_the_person
    item = app_item("dev", installations_ok: false)
    assert_equal :manual, item.status
    assert_includes item.detail, "Must be an org owner"
  end

  class FakeApp
    attr_reader :set

    def initialize(url) = @url = url

    def hook_url = @url

    def set_hook(url, secret) = (@set = [url, secret])
  end

  def write_webhook_secrets(env, key: nil, secret: nil)
    Fixture.write(@root, "editor/api/.secrets/#{env}", key ? "GITHUB_APP_PRIVATE_KEY=#{key}\n" : "OTHER=1\n")
    Fixture.write(@root, "editor/server/.secrets/#{env}", secret ? "WEBHOOK_SECRET=#{secret}\n" : "OTHER=1\n")
  end

  def webhook_items(plan) = plan.items.select { |i| i.kind == "webhook" }

  def test_the_webhook_of_the_editors_app_is_set_in_production_when_it_points_elsewhere
    write_webhook_secrets("production", key: %("-----BEGIN-----\\nabc\\n-----END-----"), secret: "hook-secret")
    app = FakeApp.new("https://old.example/hook")
    asked = []
    plan = plan("production", github_app: ->(slug, client_id, key) { asked << [slug, client_id, key]; app })
    item = webhook_items(plan).first
    assert_equal :create, item.status
    assert_equal [["schnackenburg-editor-production", "Iv23licDc1FQiWBGaARJ", %(-----BEGIN-----\\nabc\\n-----END-----)]], asked
    item.action.call
    assert_equal ["https://editor.schnackenburg.de/api/hook/github", "hook-secret"], app.set
  end

  def test_a_webhook_that_points_right_is_ok
    write_webhook_secrets("production", key: "k", secret: "s")
    plan = plan("production", github_app: ->(*) { FakeApp.new("https://editor.schnackenburg.de/api/hook/github") })
    assert_equal [:ok], webhook_items(plan).map(&:status)
  end

  def test_without_the_key_the_webhook_is_left_to_the_person_and_dev_has_none
    write_webhook_secrets("production", secret: "s")
    item = webhook_items(plan("production")).first
    assert_equal :manual, item.status
    assert_includes item.detail, "are needed (then apply sets the webhook"
    assert_empty webhook_items(plan("dev"))
  end

  def test_a_failing_github_app_call_is_left_to_the_person
    write_webhook_secrets("production", key: "k", secret: "s")
    plan = plan("production", github_app: ->(*) { raise Infra::GitHubApp::Error, "GET /app/hook/config failed (401) Bad credentials" })
    assert_equal [:manual], webhook_items(plan).map(&:status)
    assert_includes webhook_items(plan).first.detail, "Bad credentials"
  end

  def test_a_domain_that_cloudflare_has_not_validated_is_waited_for_and_one_in_error_is_left_to_the_person
    domains, = everything("dev")
    host = domains.values.flatten.first
    pending = FakeHttp.new(domains, host => { "status" => "pending", "validation_data" => { "status" => "pending", "error_message" => "" } })
    item = plan("dev", http: pending).items.find { |i| i.kind == "domain" && i.title.start_with?(host) }
    assert_equal :wait, item.status
    assert_includes item.detail, "Cloudflare says pending"
    assert_includes item.detail, "no certificate yet"
    assert_includes item.ready.call, "still pending"
    broken = FakeHttp.new(domains, host => { "status" => "error", "validation_data" => { "error_message" => "CNAME record not set" } })
    item = plan("dev", http: broken).items.find { |i| i.kind == "domain" && i.title.start_with?(host) }
    assert_equal :sync, item.status
    assert_includes item.detail, "error: CNAME record not set"
    item.action.call
    assert_equal "PATCH", broken.calls.last[0]
    assert_match %r{/domains/#{Regexp.escape(host)}\z}, broken.calls.last[1]
    active = FakeHttp.new(domains, host => { "status" => "active" })
    assert_equal :ok, plan("dev", http: active).items.find { |i| i.kind == "domain" && i.title.start_with?(host) }.status
  end

  def test_a_domain_held_by_an_old_project_that_is_not_in_infra_yaml_is_moved
    domains, = everything("production")
    project = "schnackenburg-editor-production"
    host = domains.fetch(project).first
    domains[project] = []
    http = FakeHttp.new(domains.merge("editor-production" => [host]))
    item = plan("production", http: http).items.find { |i| i.kind == "domain" && i.title == "#{host} at #{project}" }
    assert_equal :create, item.status
    assert_includes item.detail, "moved from editor-production"
    item.action.call
    assert_equal [["DELETE", "/pages/projects/editor-production/domains/#{host}"], ["POST", "/pages/projects/#{project}/domains"]], http.calls.last(2).map { |c| c[0, 2] }
  end

  def test_a_rule_that_is_about_the_default_branch_is_made_about_main_before_dev_becomes_the_default
    rules = ["main requires test", "dev requires test", "main requires from-staging"]
    repos = { "hallo-schnackenburg/editor" => rules, "hallo-schnackenburg/id" => rules }
    runner = FakeRunner.new(rulesets: repos, branches: %w[hallo-schnackenburg/id:dev hallo-schnackenburg/editor:dev], default_branch: "main",
                            ruleset_refs: { "main requires test" => "~DEFAULT_BRANCH", "main requires from-staging" => "~DEFAULT_BRANCH" })
    plan = plan("dev", runner: runner)
    stale = plan.items.select { |i| i.kind == "ruleset" && i.status == :sync }
    assert_equal ["hallo-schnackenburg/editor: main requires from-staging", "hallo-schnackenburg/editor: main requires test",
                  "hallo-schnackenburg/id: main requires from-staging", "hallo-schnackenburg/id: main requires test"], stale.map(&:title).sort
    defaults = plan.items.select { |i| i.kind == "default_branch" }
    assert_equal [:sync, :sync], defaults.map(&:status)
    editor_items = plan.items.select { |i| i.title.start_with?("hallo-schnackenburg/editor") }
    assert_operator editor_items.index { |i| i.kind == "default_branch" }, :>, editor_items.rindex { |i| i.kind == "ruleset" }
    stale.each { |i| i.action.call }
    defaults.each { |i| i.action.call }
    assert(runner.calls.any? { |c| c[0, 4] == ["gh", "api", "-X", "PATCH"] && c[4] == "repos/hallo-schnackenburg/editor" && c.last == "default_branch=dev" })
    assert_includes runner.stdins.join, "refs/heads/main"
  end

  def test_rulesets_are_looked_at_once_not_per_environment
    assert_empty statuses(plan("production"), "ruleset")
    assert_empty statuses(plan("production"), "branch")
  end

  def test_the_repositories_that_release_through_dev_get_the_branch_and_two_more_rulesets
    plan = plan("dev")
    assert_equal({ "hallo-schnackenburg/id: dev" => :create, "hallo-schnackenburg/id: staging" => :create, "hallo-schnackenburg/editor: dev" => :create, "hallo-schnackenburg/editor: staging" => :create }, statuses(plan, "branch"))
    rulesets = statuses(plan, "ruleset").keys
    %w[id editor].each do |repo|
      assert_includes rulesets, "hallo-schnackenburg/#{repo}: main requires test"
      assert_includes rulesets, "hallo-schnackenburg/#{repo}: dev requires test"
      assert_includes rulesets, "hallo-schnackenburg/#{repo}: main requires from-staging"
    end
    refute(rulesets.any? { |title| title.include?("news: dev") || title.include?("news: main requires from-staging") })
    commands = plan.items.flat_map(&:commands)
    assert_includes commands, "gh api -X POST repos/hallo-schnackenburg/editor/git/refs -f ref=refs/heads/dev -f sha=$(gh api repos/hallo-schnackenburg/editor/git/ref/heads/main --jq .object.sha)"
    dev = commands.find { |c| c.start_with?("gh api -X POST repos/hallo-schnackenburg/editor/rulesets") && c.include?("refs/heads/dev") }
    assert_includes dev, %("context": "test")
    from_dev = commands.find { |c| c.start_with?("gh api -X POST repos/hallo-schnackenburg/id/rulesets") && c.include?(%("context": "from-staging")) }
    assert_includes from_dev, "refs/heads/main"
  end

  def test_the_branch_dev_is_made_from_main_when_it_is_missing
    runner = FakeRunner.new(branches: %w[hallo-schnackenburg/id:dev hallo-schnackenburg/id:staging])
    plan = plan("dev", runner: runner)
    assert_equal({ "hallo-schnackenburg/id: dev" => :ok, "hallo-schnackenburg/id: staging" => :ok, "hallo-schnackenburg/editor: dev" => :create, "hallo-schnackenburg/editor: staging" => :create }, statuses(plan, "branch"))
    plan.items.find { |i| i.kind == "branch" && i.status == :create }.action.call
    assert_includes runner.calls, ["gh", "api", "-X", "POST", "repos/hallo-schnackenburg/editor/git/refs", "-f", "ref=refs/heads/dev", "-f", "sha=abc123"]
  end

  def test_cloudflare_errors_are_raised_with_the_message
    http = ->(*) { [403, JSON.generate(success: false, errors: [{ code: 10_000, message: "Authentication error" }])] }
    error = assert_raises(Infra::Cloudflare::Error) { plan("dev", http: http) }
    assert_match(/403.*10000: Authentication error/, error.message)
  end

  def selected_app(slug, id: 7) = installation(slug).merge("id" => id, "repository_selection" => "selected")

  def other_app(slug, **runner_options)
    runner = FakeRunner.new(**runner_options)
    [plan("dev", runner: runner).items.find { |i| i.title == "GitHub App #{slug}" }, runner]
  end

  ACTIONS_SYNC_REPOS = %w[database-dev database-staging database-test database-production].freeze

  def test_another_app_that_is_not_installed_is_left_to_the_person
    item, = other_app("actions-sync-across-consumers")
    assert_equal :manual, item.status
    assert_includes item.detail, "https://github.com/apps/actions-sync-across-consumers"
    assert_includes item.detail, "database-dev, database-staging, database-test, database-production"
  end

  def test_an_app_on_all_repositories_is_ok
    item, = other_app("actions-sync-across-consumers", installations: [installation("actions-sync-across-consumers").merge("id" => 7, "repository_selection" => "all")])
    assert_equal :ok, item.status
  end

  def test_an_app_that_has_all_its_repositories_is_ok
    item, = other_app("actions-sync-across-consumers", installations: [selected_app("actions-sync-across-consumers")], app_repos: ACTIONS_SYNC_REPOS + ["other"])
    assert_equal :ok, item.status
  end

  def test_only_the_missing_repositories_are_added
    item, runner = other_app("actions-sync-across-consumers", installations: [selected_app("actions-sync-across-consumers")], app_repos: ["database-dev"])
    assert_equal :create, item.status
    assert_equal "adds database-staging, database-test, database-production", item.detail
    item.action.call
    assert_includes runner.calls, ["gh", "api", "-X", "PUT", "user/installations/7/repositories/42"]
    assert_equal 3, runner.calls.count { |c| c[0..3] == ["gh", "api", "-X", "PUT"] }
  end

  def test_when_gh_cannot_tell_which_repositories_are_there_all_are_added
    item, runner = other_app("actions-sync-across-consumers", installations: [selected_app("actions-sync-across-consumers")])
    assert_equal :create, item.status
    assert_includes item.detail, "adds database-dev, database-staging, database-test, database-production (cannot tell"
    item.action.call
    assert_equal 4, runner.calls.count { |c| c[0..3] == ["gh", "api", "-X", "PUT"] }
  end

  def test_the_apps_are_looked_at_in_the_first_environment_only
    assert_nil plan("production").items.find { |i| i.title == "GitHub App actions-sync-across-consumers" }
  end
  def test_the_token_of_infra_yaml_becomes_the_variable_of_the_production_sites
    config = Infra::Config.load
    config.analytics_apps.each { |app| config.apps[app]["analytics"] = nil }
    config.apps["news"]["analytics"] = "0123456789abcdef0123456789abcdef"
    config.apps["calendar"]["analytics"] = "fedcba9876543210fedcba9876543210"
    config.apps["photos"]["analytics"] = "<paste the token>" # not a token: as if none were there
    @config = config
    runner = FakeRunner.new(variables: { "hallo-schnackenburg/news" => { "WEB_ANALYTICS_TOKEN" => "0123456789abcdef0123456789abcdef" }, "hallo-schnackenburg/calendar" => { "WEB_ANALYTICS_TOKEN" => "old" } })
    p = plan("production", runner: runner)
    assert_equal({ "hallo-schnackenburg/calendar: WEB_ANALYTICS_TOKEN" => :sync, "hallo-schnackenburg/news: WEB_ANALYTICS_TOKEN" => :ok,
                   "hallo-schnackenburg/photos: WEB_ANALYTICS_TOKEN" => :manual, "hallo-schnackenburg/website: WEB_ANALYTICS_TOKEN" => :manual }, statuses(p, "analytics").sort.to_h)
    assert_includes p.items.find { |i| i.title == "hallo-schnackenburg/photos: WEB_ANALYTICS_TOKEN" }.detail, "fotos.schnackenburg.de"
    p.apply
    assert_equal [%w[hallo-schnackenburg/calendar WEB_ANALYTICS_TOKEN fedcba9876543210fedcba9876543210]], runner.variable_sets
  end

  def test_the_dev_sites_do_not_count
    assert_empty plan("dev").items.select { |i| i.kind == "analytics" }
  end
end
