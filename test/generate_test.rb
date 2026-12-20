# frozen_string_literal: true

require_relative "test_helper"

class GenerateTest < Minitest::Test
  def setup
    @config = Infra::Config.load
    @root = Dir.mktmpdir
    Fixture.build(@config, @root)
  end

  def teardown = FileUtils.remove_entry(@root)

  def read(file) = File.read(File.join(@root, file))

  def change(file, from, to)
    text = read(file)
    assert_includes text, from
    File.write(File.join(@root, file), text.sub(from, to))
  end

  def generate(**options) = Infra::Generate.new(@config, @root, **options).run

  def findings = Infra::Check.new(@config, @root).run.findings

  def test_a_consistent_tree_is_left_alone
    result = generate
    assert_empty result.changed
    assert_empty result.manual
  end

  def test_wrong_values_are_replaced_and_a_comment_after_them_stays
    change("editor/worker/wrangler.toml", %(S3_BUCKET = "schnackenburg-database-production" # the bucket), %(S3_BUCKET = "old" # the bucket))
    change("calendar/wrangler.production.toml", %(name = "schnackenburg-calendar-production"), %(name = "schnackenburg-calendar"))
    result = generate
    assert_equal ["calendar/wrangler.production.toml", "editor/worker/wrangler.toml"], result.changed.sort
    assert_includes read("editor/worker/wrangler.toml"), %(S3_BUCKET = "schnackenburg-database-production" # the bucket)
    assert_empty findings
  end

  def test_a_missing_variable_is_added_to_its_table
    change("editor/worker/wrangler.toml", %(PHOTOS_ORIGINS = "https://fotos.schnackenburg.de"\n), "")
    generate
    assert_includes read("editor/worker/wrangler.toml"), %(PHOTOS_ORIGINS = "https://fotos.schnackenburg.de")
    assert_empty findings
  end

  def test_a_missing_binding_is_added_as_an_entry
    change("editor/worker/wrangler.toml", %([[env.production.services]]\nbinding = "ID"), %([[env.production.services]]\nbinding = "OTHER"))
    generate
    assert_includes read("editor/worker/wrangler.toml"), %([[env.production.services]]\nbinding = "ID"\nservice = "schnackenburg-id-worker-production")
    assert_empty findings
  end

  def test_what_it_cannot_know_comes_back_as_manual
    FileUtils.rm(File.join(@root, "news/wrangler.dev.toml"))
    change("website/.github/workflows/build.yml", "schnackenburg-website-$env", "schnackenburg-website")
    manual = generate.manual
    assert_equal ["news/wrangler.dev.toml", "website/.github/workflows/build.yml"], manual.map(&:file).sort
    assert_equal 'project="schnackenburg-website-$env"', manual.find { |m| m.file.start_with?("website") }.expected
  end

  def test_a_second_run_changes_nothing
    change("id/wrangler.toml", 'ISSUER = "https://id.schnackenburg.de"', 'ISSUER = "x"')
    refute_empty generate.changed
    assert_empty generate.changed
  end

  def test_without_write_nothing_is_written
    change("id/wrangler.toml", 'ISSUER = "https://id.schnackenburg.de"', 'ISSUER = "x"')
    assert_equal ["id/wrangler.toml"], generate(write: false).changed
    assert_includes read("id/wrangler.toml"), 'ISSUER = "x"'
  end
end
