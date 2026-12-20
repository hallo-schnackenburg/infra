# frozen_string_literal: true

require_relative "test_helper"

class CheckTest < Minitest::Test
  def setup
    @config = Infra::Config.load
    @root = Dir.mktmpdir
    Fixture.build(@config, @root)
  end

  def teardown = FileUtils.remove_entry(@root)

  def check = Infra::Check.new(@config, @root).run

  def change(file, from, to)
    path = File.join(@root, file)
    text = File.read(path)
    assert_includes text, from
    File.write(path, text.sub(from, to))
  end

  def test_a_consistent_tree_has_no_findings
    result = check
    assert_empty result.findings.map(&:to_a)
    assert_operator result.checked, :>, 40
  end

  def test_a_missing_file_is_a_finding
    FileUtils.rm(File.join(@root, "news/wrangler.dev.toml"))
    assert_equal ["news/wrangler.dev.toml"], check.findings.map(&:file)
  end

  def test_a_pages_project_without_the_environment
    change("calendar/wrangler.production.toml", "schnackenburg-calendar-production", "schnackenburg-calendar")
    finding = check.findings.fetch(0)
    assert_equal "calendar/wrangler.production.toml", finding.file
    assert_equal 'name = "schnackenburg-calendar-production"', finding.expected
    assert_equal 'name = "schnackenburg-calendar"', finding.found
  end

  def test_a_service_binding_to_the_worker_of_another_environment
    change("photos/wrangler.production.toml", 'service = "schnackenburg-api-worker-production"', 'service = "schnackenburg-api-worker-dev"')
    findings = check.findings
    assert_equal ["photos/wrangler.production.toml"], findings.map(&:file)
    assert_equal 'service = "schnackenburg-api-worker-production"', findings.first.expected
  end

  def test_a_missing_variable_of_the_worker_names_the_line_to_add
    change("editor/api/wrangler.toml", %(PHOTOS_ORIGINS = "https://fotos.schnackenburg.de"\n), "")
    finding = check.findings.fetch(0)
    assert_equal "editor/api/wrangler.toml", finding.file
    assert_equal 'PHOTOS_ORIGINS = "https://fotos.schnackenburg.de"', finding.expected
    assert_match(/not set in \[env.production.vars\]/, finding.found)
  end

  def test_a_missing_id_binding_of_the_worker
    change("editor/api/wrangler.toml", %([[env.production.services]]\nbinding = "ID"), %([[env.production.services]]\nbinding = "OTHER"))
    finding = check.findings.fetch(0)
    assert_includes finding.expected, 'service = "schnackenburg-id-worker-production"'
    assert_equal 'no [[env.production.services]] with binding = "ID"', finding.found
  end

  def test_the_issuer_cookie_domain_and_database_of_the_sign_in_service
    change("id/wrangler.toml", 'COOKIE_DOMAIN = ".dev.schnackenburg.de"', 'COOKIE_DOMAIN = ".schnackenburg.de"')
    change("id/wrangler.toml", 'database_name = "schnackenburg-id-production"', 'database_name = "schnackenburg-id"')
    assert_equal ['COOKIE_DOMAIN = ".dev.schnackenburg.de"', 'database_name = "schnackenburg-id-production"'], check.findings.map(&:expected)
  end

  def test_a_workflow_that_does_not_name_the_project_of_the_environment
    change("website/.github/workflows/build.yml", "schnackenburg-website-$env", "schnackenburg-website")
    assert_equal ["website/.github/workflows/build.yml"], check.findings.map(&:file)
  end

  def test_the_editor_has_a_host_in_every_environment
    assert_equal "editor.dev.schnackenburg.de", @config.host("editor", "dev")
    assert_equal "editor.schnackenburg.de", @config.host("editor", "production")
  end

  def test_the_hub_must_be_the_one_of_the_editors_worker_of_the_environment
    change("editor/api/wrangler.toml", 'script_name = "schnackenburg-editor-worker-production"', 'script_name = "schnackenburg-editor-worker-dev"')
    assert_equal ['script_name = "schnackenburg-editor-worker-production"'], check.findings.map(&:expected)
  end
end
