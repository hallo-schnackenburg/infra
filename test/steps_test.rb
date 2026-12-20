# frozen_string_literal: true

require_relative "test_helper"

class StepsTest < Minitest::Test
  class Terminal < StringIO
    def winsize = [24, 40]
  end

  def steps(out, tty:, times: [0])
    Infra::Steps.new(out, tty: tty, color: false, interval: 0.001, clock: -> { times.size > 1 ? times.shift : times.first })
  end

  def test_in_a_log_a_step_has_a_line_when_it_begins_and_one_when_it_ends
    out = StringIO.new
    steps(out, tty: false, times: [0, 65]).step("Wait") { nil }
    assert_equal "… Wait\n✓ Wait  1:05\n", out.string
  end

  def test_in_a_terminal_the_line_is_drawn_over_and_the_cursor_comes_back
    out = Terminal.new
    steps(out, tty: true).step("Wait") { sleep 0.05 and "Done" }
    assert_operator out.string.scan("\r\e[J").size, :>, 3
    assert_equal 1, out.string.count("\n")
    assert out.string.end_with?("✓ Done\n\e[?25h")
  end

  def test_a_line_never_gets_wider_than_the_terminal
    out = Terminal.new
    steps(out, tty: true, times: [0, 600]).step("x" * 100) { sleep 0.02 }
    out.string.split(/[\r\n]/).each { |line| assert_operator line.gsub(/\e\[[?\d]*[a-zA-Z]/, "").size, :<=, 40 }
  end

  def test_a_step_that_fails_is_marked_and_the_cursor_comes_back_also_on_ctrl_c
    [RuntimeError, Interrupt].each do |error|
      out = Terminal.new
      assert_raises(error) { steps(out, tty: true).step("Wait") { raise error, "no" } }
      assert out.string.end_with?("✗ Wait\n\e[?25h")
    end
  end

  # What a terminal shows at the end: the sequences Steps uses, played on a list of lines.
  def screen(raw)
    lines = [+""]
    row = 0
    raw.scan(/\e\[\d*A|\e\[J|\e\[\?25[lh]|\r|\n|[^\e\r\n]+/) do |part|
      case part
      when /A\z/ then row -= part[/\d+/].to_i
      when "\e[J" then lines = lines[0, row] + [+""]
      when "\n" then (row += 1) && (lines[row] ||= +"")
      when /\A[^\e\r]/ then lines[row] << part
      end
    end
    lines.reject(&:empty?)
  end

  def test_steps_that_run_at_the_same_time_leave_one_line_each_in_the_order_they_end
    out = Terminal.new
    steps = steps(out, tty: true)
    first = steps.start("first")
    second = steps.start("second")
    third = steps.start("third")
    sleep 0.02
    second.done(detail: "2 ok")
    assert_equal 3, screen(out.string).size
    steps.note("a note")
    third.discard
    first.failed
    assert_equal ["✓ second  2 ok", "a note", "✗ first"], screen(out.string)
  end

  def test_stop_ends_everything_once
    out = Terminal.new
    steps = steps(out, tty: true)
    line = steps.start("first")
    steps.start("second")
    steps.stop
    line.done
    assert_equal ["✗ first", "✗ second"], screen(out.string)
    assert out.string.end_with?("\e[?25h")
  end

  def test_the_detail_gives_way_to_the_name_in_a_narrow_window
    out = Terminal.new
    line = steps(out, tty: true, times: [0, 600]).start("Pages")
    line.detail = "y" * 100
    sleep 0.02
    line.done(detail: "y" * 100)
    screen(out.string).each { |shown| assert_operator shown.size, :<=, 40 }
    assert_match(/\A✓ Pages  y+…  10:00\z/, screen(out.string).last)
  end

  def test_a_picture_is_one_write_so_that_nothing_flickers
    writes = []
    out = Terminal.new
    out.define_singleton_method(:print) { |text| writes << text }
    steps = steps(out, tty: true)
    lines = %w[first second].map { |text| steps.start(text) }
    sleep 0.02
    lines.each(&:done)
    erasing = writes.select { |text| text.include?("\e[J") }
    refute_empty erasing
    erasing.each { |text| assert_match(/first|second/, text) }
  end
end
