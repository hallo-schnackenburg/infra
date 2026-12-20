# frozen_string_literal: true

require_relative "test_helper"

class DeriveTest < Minitest::Test
  def setup
    @config = Infra::Config.load
    @root = Dir.mktmpdir
    Fixture.build(@config, @root)
    @derive = Infra::Derive.new(@config, @root)
  end

  def teardown = FileUtils.remove_entry(@root)

  def test_the_dev_environment_becomes_a_file_of_its_own_with_the_name_and_the_data_repository_of_the_environment
    text = @derive.toml("worker", "pr-12")
    assert_includes text, %(name = "schnackenburg-worker-pr-12")
    assert_includes text, %(DATA_REPO = "hallo-schnackenburg-dev/database-pr-12")
    assert_includes text, %(S3_BUCKET = "schnackenburg-database-dev")
    assert_includes text, %(service = "schnackenburg-id-worker-dev")
    assert_includes text, "[[services]]"
    refute_includes text, "[env."
    refute_includes text, "production"
  end

  def test_a_pull_request_worker_has_no_address_of_its_own
    assert_includes @derive.toml("worker", "pr-1"), "workers_dev = false"
  end

  def test_the_d1_database_of_the_environment_replaces_the_one_of_dev
    text = @derive.toml("id", "pr-3", database_id: "abc")
    assert_includes text, %(database_name = "schnackenburg-id-pr-3")
    assert_includes text, %(database_id = "abc")
    refute_includes text, "schnackenburg-id-dev"
  end

  def test_an_app_with_a_database_needs_it_to_be_made_first
    assert_raises(Infra::Derive::Error) { @derive.toml("id", "pr-3") }
  end

  def test_dev_and_production_are_not_derived
    assert_raises(Infra::Derive::Error) { @derive.toml("worker", "dev") }
  end

  def test_the_file_is_written_next_to_the_wrangler_toml
    file = @derive.write("worker", "pr-12")
    assert_equal File.join(@root, "editor/worker/wrangler.pr-12.toml"), file
  end
end
