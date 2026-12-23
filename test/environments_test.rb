# frozen_string_literal: true

require_relative "test_helper"

# The names that follow from an environment, the lasting ones and the one of a developer (local-<name>).
class EnvironmentsTest < Minitest::Test
  def setup = @config = Infra::Config.load

  def test_the_environments_of_infra_yaml_and_no_others_can_be_applied
    %w[dev staging test production].each { |env| assert @config.valid_env?(env), env }
    %w[pr-7 local-sven elsewhere].each { |env| refute @config.valid_env?(env), env }
  end

  def test_names_of_local_environments
    assert @config.local?("local-sven")
    ["local-", "local-a; rm", "pr-12", "dev", "staging", "production"].each { |env| refute @config.local?(env), env }
  end

  def test_a_local_environment_has_data_of_its_own_and_the_pictures_of_dev
    assert_equal "hallo-schnackenburg/database-local-sven", @config.data_repo_slug("local-sven")
    assert_equal "hallo-schnackenburg/database-dev", @config.data_repo_source
    assert_equal @config.bucket("dev"), @config.bucket("local-sven")
    refute_equal @config.bucket("dev"), @config.bucket("staging")
  end
end
