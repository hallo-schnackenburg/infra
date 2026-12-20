# frozen_string_literal: true

module Infra
  # The wrangler file of a short-lived environment (pr-<number>, local-<name>): the `dev` environment of the wrangler.toml of an app, written out as a file
  # of its own (no [env.*], the name complete), with what belongs to the environment replaced: the name of the Worker, the data repository (the clone of
  # the environment) and, where the app has one, the D1 database. Everything else is dev's: its bindings, its vars, its service bindings.
  # Deploy with `wrangler deploy -c <file>`; the file is next to the wrangler.toml because paths in it (main, migrations_dir) are relative to it.
  class Derive
    class Error < StandardError; end

    HEADER = /\A\s*(\[\[|\[)\s*([A-Za-z0-9_.\-"]+?)\s*\]\]?\s*(?:#.*)?\z/
    KEPT_KEYS = %w[main compatibility_date compatibility_flags].freeze

    def initialize(config, root)
      @config = config
      @root = root
    end

    # Where the file is written: next to the wrangler.toml of the app.
    def path(app, env)
      File.join(dir(app), "wrangler.#{env}.toml")
    end

    # `database_id` is the id of the D1 database of the environment (infra apply made it); only apps with a D1 database need it.
    def toml(app, env, database_id: nil)
      raise Error, "#{env} is not a short-lived environment" unless @config.ephemeral?(env)

      worker = @config.name(app, :worker, env) or raise Error, "#{app} has no Worker"
      source = File.join(dir(app), "wrangler.toml")
      raise Error, "#{source} does not exist" unless File.file?(source)

      out = ["# Made by `bin/infra wrangler --app #{app} --env #{env}` from the dev environment of wrangler.toml; do not edit, do not commit.", "name = #{worker.inspect}"]
      sections(File.readlines(source, chomp: true)).each do |header, array, lines|
        if header.nil?
          out.concat(lines.select { |line| KEPT_KEYS.include?(line[/\A\s*([A-Za-z_]+)\s*=/, 1]) })
          next
        end
        next unless header == "env.dev" || header.start_with?("env.dev.")

        inner = header.delete_prefix("env.dev").delete_prefix(".")
        body = lines.reject { |line| line.strip.empty? || line.strip.start_with?("#") }
        body = body.map { |line| line.match?(/\A\s*workers_dev\s*=/) ? "workers_dev = false" : line } if inner.empty?
        body = replace(body, "DATA_REPO", @config.data_repo_slug(env), add: false) if inner == "vars"
        if inner == "d1_databases"
          raise Error, "the D1 database of #{env} is not known yet: run `bin/infra apply --env #{env}` first" unless database_id

          body = replace(replace(body, "database_name", @config.name(app, :d1, env)), "database_id", database_id)
        end
        out << ""
        out << (inner.empty? ? nil : "#{array ? '[[' : '['}#{inner}#{array ? ']]' : ']'}")
        out.concat(body)
      end
      "#{out.compact.join("\n").gsub(/\n{3,}/, "\n\n")}\n"
    end

    def write(app, env, database_id: nil)
      file = path(app, env)
      File.write(file, toml(app, env, database_id: database_id))
      file
    end

    private

    def dir(app) = @config.worker_dir(app, @root) || raise(Error, "#{app} has no Worker folder")

    # [[header, array?, lines]]: the part before the first header has the header nil.
    def sections(lines)
      result = [[nil, false, []]]
      lines.each do |line|
        if (match = line.match(HEADER))
          result << [match[2], match[1] == "[[", []]
        else
          result.last[2] << line
        end
      end
      result
    end

    # The line of the key gets the value; a key that is not there is added.
    def replace(lines, key, value, add: true)
      found = false
      replaced = lines.map do |line|
        next line unless line.match?(/\A\s*#{key}\s*=/)

        found = true
        "#{key} = #{value.inspect}"
      end
      found || !add ? replaced : replaced + ["#{key} = #{value.inspect}"]
    end
  end
end
