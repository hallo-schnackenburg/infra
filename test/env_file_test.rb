# frozen_string_literal: true

require_relative "test_helper"

class EnvFileTest < Minitest::Test
  def test_reads_values_skips_comments_and_empty_values_and_keeps_what_is_set
    Dir.mktmpdir do |dir|
      path = File.join(dir, ".env")
      File.write(path, "# comment\nA=1\nexport B=\"two words\"\nC='3'\nD=\nE=from file\n  # F=no\n")
      env = { "E" => "already" }
      assert_equal %w[A B C], Infra::EnvFile.load(path, env)
      assert_equal({ "A" => "1", "B" => "two words", "C" => "3", "E" => "already" }, env)
    end
  end

  def test_a_missing_file_is_nothing
    assert_empty Infra::EnvFile.load("/nonexistent/.env", {})
  end
end
