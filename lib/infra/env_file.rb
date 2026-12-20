# frozen_string_literal: true

module Infra
  # Reads KEY=value lines of a `.env` file into the environment, without replacing what is already set there. Comments (#) and empty lines are
  # skipped; a value may be in single or double quotes. Never prints values.
  module EnvFile
    module_function

    # Returns the names of the variables it set.
    def load(path, env = ENV)
      return [] unless File.exist?(path)

      File.readlines(path, chomp: true).filter_map do |line|
        m = line.match(/\A\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*\z/)
        next unless m && !line.lstrip.start_with?("#")

        value = m[2].sub(/\A(["'])(.*)\1\z/, '\2')
        next if value.empty? || !env[m[1]].to_s.empty?

        env[m[1]] = value
        m[1]
      end
    end
  end
end
