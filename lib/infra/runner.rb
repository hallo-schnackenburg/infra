# frozen_string_literal: true

require "open3"

module Infra
  # Runs a command (wrangler, gh); the only place that does. Tests pass a fake with the same `run`.
  class Runner
    Result = Struct.new(:out, :err, :ok, keyword_init: true)

    GUARD = Mutex.new
    FOLDERS = Hash.new { |locks, folder| locks[folder] = Mutex.new }

    # Commands are run at the same time by different groups of the plan, but never two `npx` commands in one folder (they share its cache).
    def run(*command, chdir: nil, stdin: nil, env: nil)
      lock = chdir && command.first == "npx" ? GUARD.synchronize { FOLDERS[File.expand_path(chdir)] } : nil
      lock ? lock.synchronize { capture(command, chdir, stdin, env) } : capture(command, chdir, stdin, env)
    end

    private

    def capture(command, chdir, stdin, env)
      out, err, status = Open3.capture3(env || {}, *command, chdir: chdir || Dir.pwd, stdin_data: stdin || "")
      Result.new(out: out, err: err, ok: status.success?)
    rescue SystemCallError => e
      Result.new(out: "", err: e.message, ok: false)
    end
  end
end
