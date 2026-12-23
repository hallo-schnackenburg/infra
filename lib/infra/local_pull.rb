# frozen_string_literal: true

module Infra
  # Keeps the checkout of the data up to date while the local apps run: one for all of them. Each site can do it by itself (`bin/serve`, PULL_INTERVAL),
  # but several at once get in each other's way (git: "cannot lock ref"). Only fast-forwards, so local commits and changes are never touched. A failure
  # is said once, and when it is over.
  class LocalPull
    INTERVAL = 30 # seconds

    def initialize(dir, steps:, runner: Runner.new, interval: INTERVAL)
      @dir = dir
      @steps = steps
      @runner = runner
      @interval = interval
    end

    def start
      @thread = Thread.new do
        loop do
          sleep @interval
          pull
        end
      end
      self
    end

    def stop = @thread&.kill

    def pull
      result = git("fetch", "--quiet")
      result = git("merge", "--ff-only", "--quiet", "@{u}") if result.ok
      if !result.ok && !@failed
        @steps.note("data      not up to date, git says: #{(result.err + result.out).strip.lines.first(3).join(' ').gsub(/\s+/, ' ')}", :red)
      elsif result.ok && @failed
        @steps.note("data      up to date again", nil)
      end
      @failed = !result.ok
    end

    private

    def git(*args) = @runner.run("git", "-C", @dir, *args)
  end
end
