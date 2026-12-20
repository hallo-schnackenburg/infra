# frozen_string_literal: true

require_relative "test_helper"

class DeployAppTest < Minitest::Test
  def setup = @dir = Dir.mktmpdir

  def teardown = FileUtils.remove_entry(@dir)

  def app(http) = Infra::DeployApp.new(org: "hallo-schnackenburg", secrets_dir: @dir, http: http, out: StringIO.new)

  def test_the_manifest_asks_for_what_the_deploys_need_and_no_events
    manifest = Infra::DeployApp.manifest("hallo-schnackenburg", "http://localhost:1/callback")
    assert_equal "schnackenburg-deploy", manifest[:name]
    assert_equal({ administration: "write", contents: "write", pull_requests: "write", metadata: "read" }, manifest[:default_permissions])
    assert_equal [], manifest[:default_events]
    assert_equal true, manifest[:public] # an app of one organization can only be installed in another when it is public
  end

  def test_the_code_is_exchanged_for_id_and_key_which_are_kept_private
    seen = nil
    http = ->(url) { seen = url; [201, JSON.generate("id" => 77, "slug" => "schnackenburg-deploy", "pem" => "-----BEGIN-----\nabc\n-----END-----\n")] }
    app(http).convert("the-code")
    assert_equal "https://api.github.com/app-manifests/the-code/conversions", seen
    credentials = Infra::DeployApp.credentials(@dir)
    assert_equal "77", credentials["DEPLOY_APP_ID"]
    assert_includes credentials["DEPLOY_APP_PRIVATE_KEY"], "BEGIN"
    assert_equal "600", format("%o", File.stat(File.join(@dir, "deploy-app.pem")).mode & 0o777)
  end

  def test_a_refused_exchange_is_an_error_and_writes_nothing
    assert_raises(Infra::DeployApp::Error) { app(->(_) { [404, "{}"] }).convert("x") }
    assert_empty Infra::DeployApp.credentials(@dir)
  end

  def test_the_page_sends_the_manifest_to_the_organization_with_the_state
    html = app(nil).send(:form, "http://localhost:1/callback")
    assert_includes html, "https://github.com/organizations/hallo-schnackenburg/settings/apps/new?state="
    assert_includes html, "&quot;name&quot;:&quot;schnackenburg-deploy&quot;"
  end

  def test_an_answer_with_another_state_is_refused
    client = StringIO.new("GET /callback?code=c&state=wrong HTTP/1.1\r\n\r\n")
    def client.print(*) = nil
    assert_raises(Infra::DeployApp::Error) { app(->(_) { [201, "{}"] }).serve(client, "http://localhost:1/callback") }
  end
end
