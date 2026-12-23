# frozen_string_literal: true

require "io/console"

module Infra
  # Shows work that goes on in steps: a heading, then one line for each step; several steps may run at the same time (from several threads). In a terminal
  # the lines of the running steps are animated at the bottom, with what they do at the moment and the time taken so far; a step that is done gets its
  # final line above them. Anywhere else (a log, a pipe) a step is a line when it begins and one when it ends.
  class Steps
    FRAMES = %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏].freeze
    MARKS = { ok: ["✓", :green], todo: ["•", :yellow], failed: ["✗", :red] }.freeze
    COLORS = { bold: 1, red: 31, green: 32, yellow: 33, cyan: 36, dim: 90 }.freeze
    SHOW_TIME_FROM = 2 # seconds: a step that is done at once needs no time

    # A step that runs. `detail` is what it does at the moment (only shown in a terminal).
    class Line
      attr_reader :text, :started
      attr_accessor :detail

      def initialize(steps, text, started)
        @steps = steps
        @text = text
        @started = started
      end

      # The step is over: `text` says what the final line says, `detail` is added to it, `mark` is one of MARKS.
      def done(text = @text, detail: nil, mark: :ok) = @steps.finish(self, text, detail, mark)

      def failed = done(mark: :failed)

      # The step had nothing to say: its line goes away.
      def discard = @steps.finish(self, nil, nil, nil)
    end

    def initialize(out = $stderr, tty: out.tty?, color: tty && ENV["NO_COLOR"].to_s.empty?, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, interval: 0.1)
      @out = out
      @tty = tty
      @color = color
      @clock = clock
      @interval = interval
      @lock = Mutex.new
      @running = []
      @drawn = 0
      @frame = 0
    end

    def tty? = @tty

    def title(text) = @out.puts("", paint(text, :bold), "")

    # A line of its own, above the running steps. `color` is one of COLORS, nil for none.
    def note(text, color = :dim) = @lock.synchronize { draw(color ? paint(text, color) : text) }

    # Text in a color, for a part of a note.
    def painted(text, color) = paint(text, color)

    # Runs the block as a step named `text`. A string the block returns is what the finished line says instead; the step gives back what the block returned.
    def step(text)
      line = start(text)
      result = yield
      line.done(result.is_a?(String) ? result : text)
      result
    rescue Exception # rubocop:disable Lint/RescueException -- also Ctrl-C: the line of the step must not stay half drawn
      line&.failed
      raise
    end

    # Begins a step and gives back its Line, to be ended with `done`, `failed` or `discard`.
    def start(text)
      line = Line.new(self, text, @clock.call)
      @lock.synchronize do
        if @tty
          first = @running.empty?
          @running << line
          draw(before: first ? "\e[?25l" : "") # no cursor
          @animation ||= Thread.new { animate }
        else
          @running << line
          @out.puts("… #{text}")
        end
      end
      line
    end

    def finish(line, text, detail, mark)
      @lock.synchronize { end_line(line, text, detail, mark) }
    end

    # Ends whatever still runs as failed (after Ctrl-C): nothing stays half drawn and the cursor is back.
    def stop
      @lock.synchronize { @running.dup.each { |line| end_line(line, line.text, nil, :failed) } }
    end

    private

    def end_line(line, text, detail, mark)
      return unless @running.delete(line)

      if mark
        final = render(*MARKS.fetch(mark), text, detail, line.started)
      elsif !@tty
        final = "– #{line.text}" # it has begun in the log, so it also ends there
      end
      draw(final, after: @tty && @running.empty? ? "\e[?25h" : "")
    end

    def animate
      loop do
        @lock.synchronize do
          if @running.empty?
            @animation = nil
            return
          end
          @frame += 1
          draw
        end
        sleep(@interval)
      end
    end

    # Takes the running lines away, writes `text` (a line that stays) and draws them again below, all in one write: in several the lines would flicker.
    # Only with the lock.
    def draw(text = nil, before: "", after: "")
      out = +before
      out << (@drawn > 1 ? "\r\e[#{@drawn - 1}A\e[J" : "\r\e[J") if @drawn.positive?
      out << text << "\n" if text
      if @tty
        shown = @running.first([height - 1, 1].max) # more than the window has could not be drawn over
        out << shown.map { |line| render(FRAMES[@frame % FRAMES.size], :cyan, line.text, line.detail, line.started) }.join("\n")
        @drawn = shown.size
      end
      @out.print(out << after)
      @out.flush
    end

    def render(mark, color, text, detail, started)
      seconds = (@clock.call - started).to_i
      time = seconds >= SHOW_TIME_FROM ? format("  %d:%02d", *seconds.divmod(60)) : ""
      detail = detail.to_s.empty? ? "" : "  #{detail.to_s.lines.first.chomp}"
      if @tty # a line that wraps could not be drawn over
        room = width - time.size - 3
        text = cut(text, room)
        detail = cut(detail, room - text.size)
      end
      "#{paint(mark, color)} #{text}#{paint(detail, :dim)}#{paint(time, :dim)}"
    end

    def cut(text, room)
      return text if text.size <= room

      room < 4 ? "" : "#{text[0, room - 1]}…"
    end

    def height = window.first

    def width = window.last

    def window
      rows, columns = @out.respond_to?(:winsize) ? @out.winsize : [24, 80]
      [rows < 2 ? 24 : rows, columns < 20 ? 80 : columns]
    rescue SystemCallError
      [24, 80]
    end

    def paint(text, color) = @color && !text.empty? ? "\e[#{COLORS.fetch(color)}m#{text}\e[0m" : text
  end
end
