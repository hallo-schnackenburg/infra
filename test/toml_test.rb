# frozen_string_literal: true

require_relative "test_helper"

class TomlTest < Minitest::Test
  TEXT = <<~TOML
    name = "worker" # the name

    [env.dev]
    workers_dev = false

    [[env.dev.services]]
    binding = "ID"
    service = "id-worker-dev"

    [[env.dev.services]]
    binding = "OTHER"
    service = "x"

    [env.dev.vars]
    URL = "https://a.example/#not-a-comment" # kept
    LIST = "a,b"
  TOML

  def toml = Infra::Toml.new(TEXT)

  def test_reads_values_of_tables_and_entries_of_arrays
    toml = self.toml
    assert_equal "worker", toml.value(toml.entries("").first, "name")
    assert_equal %w[ID OTHER], toml.entries("env.dev.services", array: true).map { |s| toml.value(s, "binding") }
    assert_equal ["id-worker-dev"], toml.entries("env.dev.services", array: true, where: %w[binding ID]).map { |s| toml.value(s, "service") }
    assert_equal "https://a.example/#not-a-comment", toml.value(toml.entries("env.dev.vars").first, "URL")
  end

  def test_a_table_and_an_array_of_the_same_name_are_not_mixed_up
    assert_empty toml.entries("env.dev.services")
    assert_empty toml.entries("env.dev.vars", array: true)
  end

  def test_missing_things_are_empty_or_nil
    toml = self.toml
    assert_empty toml.entries("env.production.vars")
    assert_nil toml.value(toml.entries("env.dev.vars").first, "NOPE")
  end

  def test_set_replaces_a_value_and_keeps_the_comment_after_it
    toml = self.toml
    toml.set(toml.entries("env.dev.vars").first, "URL", "https://b.example")
    assert_includes toml.to_s, %(URL = "https://b.example" # kept\n)
    assert_includes toml.to_s, %(LIST = "a,b"\n)
  end

  def test_set_adds_a_missing_key_after_the_last_line_with_content
    text = "[a]\nx = \"1\"\n\n[b]\ny = \"2\"\n"
    toml = Infra::Toml.new(text)
    toml.set(toml.entries("a").first, "z", "3")
    assert_equal "[a]\nx = \"1\"\nz = \"3\"\n\n[b]\ny = \"2\"\n", toml.to_s
  end

  def test_append_adds_an_entry_at_the_end_and_to_s_is_otherwise_the_text
    toml = self.toml
    assert_equal TEXT, toml.to_s
    toml.append("env.dev.services", true, [%w[binding NEW], %w[service s]])
    assert_equal "#{TEXT}\n[[env.dev.services]]\nbinding = \"NEW\"\nservice = \"s\"\n", toml.to_s
  end
end
