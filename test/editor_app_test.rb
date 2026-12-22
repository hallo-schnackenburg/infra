# frozen_string_literal: true

require_relative "test_helper"

class EditorAppTest < Minitest::Test
  MADE = { "slug" => "schnackenburg-editor-test", "client_id" => "Iv_new", "client_secret" => "cs", "webhook_secret" => "ws", "pem" => "-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----\n" }.freeze

  def setup
    @config = Infra::Config.load
    @root = Dir.mktmpdir
    Fixture.build(@config, @root)
  end

  def teardown = FileUtils.remove_entry(@root)

  def app(status: 201) = Infra::EditorApp.new(@config, @root, "test", http: ->(_) { [status, JSON.generate(MADE)] }, out: StringIO.new)

  def test_the_manifest_has_the_addresses_permissions_and_events_the_plan_asks_for
    manifest = app.send(:manifest, "http://localhost:1/callback")
    assert_equal "schnackenburg-editor-test", manifest[:name]
    assert_equal ["https://editor.test.schnackenburg.de/api/auth/callback"], manifest[:callback_urls]
    assert_equal "https://editor.test.schnackenburg.de/api/hook/github", manifest[:hook_attributes][:url]
    assert_equal Infra::Plan::APP_PERMISSIONS, manifest[:default_permissions].transform_keys(&:to_s)
    assert_equal Infra::Plan::APP_EVENTS, manifest[:default_events]
    assert_includes app.send(:form, "http://localhost:1/callback"), "&quot;name&quot;:&quot;schnackenburg-editor-test&quot;"
  end

  def test_what_github_gives_goes_to_the_workers
    app.convert("code")
    server = File.join(@root, "editor/server/.secrets/test")
    api = File.join(@root, "editor/api/.secrets/test")
    assert_equal "GITHUB_CLIENT_SECRET=cs\nWEBHOOK_SECRET=ws\n", File.read(server)
    assert_equal "GITHUB_APP_PRIVATE_KEY=-----BEGIN RSA PRIVATE KEY-----\\nabc\\n-----END RSA PRIVATE KEY-----\n", File.read(api)
    assert_equal ["600"], [server, api].map { |file| format("%o", File.stat(file).mode & 0o777) }.uniq
    %w[server api].each do |dir|
      toml = Infra::Toml.new(File.read(File.join(@root, "editor/#{dir}/wrangler.toml")))
      assert_equal "Iv_new", toml.value(toml.entries("env.test.vars").first, "GITHUB_CLIENT_ID")
      refute_equal "Iv_new", toml.value(toml.entries("env.dev.vars").first, "GITHUB_CLIENT_ID")
    end
  end

  def test_a_refused_exchange_writes_nothing
    assert_raises(Infra::DeployApp::Error) { app(status: 404).convert("x") }
    refute_path_exists File.join(@root, "editor/server/.secrets/test")
  end
end
