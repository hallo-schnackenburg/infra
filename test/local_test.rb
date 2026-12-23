# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# The environment of a developer (bin/infra local): a data repository of their own, and the local Workers told to use it.
class LocalTest < Minitest::Test
  Result = Infra::Runner::Result

  class Runner
    attr_reader :calls

    def initialize(there:) = (@there, @calls = there, [])

    def run(*command, **)
      @calls << command.join(" ")
      case command.join(" ")
      when %r{\Agh api repos/\S+ --jq \.full_name} then @there ? ok("x") : Result.new(out: "", err: "Not Found (HTTP 404)", ok: false)
      when /installations/ then ok(command.include?("PUT") ? "" : JSON.generate("id" => 7, "app_slug" => "schnackenburg-editor-dev", "repository_selection" => "selected"))
      when /--jq \.id/ then ok("42\n")
      else ok("token\n")
      end
    end

    def ok(out) = Result.new(out: out, err: "", ok: true)
  end

  def in_root(text)
    Dir.mktmpdir do |root|
      Infra::Local::SECRETS.each do |file|
        FileUtils.mkdir_p(File.dirname(File.join(root, file)))
        File.write(File.join(root, file), text)
      end
      yield root
    end
  end

  def set_up(root, there: false)
    runner = Runner.new(there: there)
    Infra::Local.new(Infra::Config.load, root, "sven", github: Infra::GitHub.new(runner), runner: runner, out: StringIO.new).set_up
    runner.calls
  end

  def test_the_data_are_a_copy_whose_workflow_is_off_before_they_come
    in_root("A=1\n") do |root|
      calls = set_up(root)
      off = calls.index { |c| c.include?("database-local-sven/actions/permissions") && c.include?("enabled=false") }
      push = calls.index { |c| c.include?(" push ") }
      assert off < push
      assert(calls.any? { |c| c.start_with?("gh api -X POST orgs/hallo-schnackenburg/repos") && c.include?("name=database-local-sven") })
      refute(calls.any? { |c| c.include?("push") && c.include?("database-dev") })
      assert(calls.any? { |c| c.include?("user/installations/7/repositories/42") })
    end
  end

  def test_the_workers_get_the_own_data_and_delete_no_pictures_and_the_rest_stays
    in_root("SECRET=a=b\nDATA_REPO=hallo-schnackenburg/database-dev\nLAST=1") do |root|
      2.times { set_up(root, there: true) }
      Infra::Local::SECRETS.each do |file|
        assert_equal "SECRET=a=b\nDATA_REPO=hallo-schnackenburg/database-local-sven\nLAST=1\nKEEP_FILES=on\n", File.read(File.join(root, file))
      end
    end
  end

  def test_what_is_there_is_not_made_again
    in_root("A=1\n") { |root| refute(set_up(root, there: true).any? { |c| c.include?("POST") || c.include?(" push ") }) }
  end

  def test_a_port_in_use_is_named
    server = TCPServer.new("127.0.0.1", 0)
    busy = ["busy", ".", ["true"], server.addr[1]]
    free = ["free", ".", ["true"], TCPServer.open("127.0.0.1", 0) { |other| other.addr[1] }]
    assert_equal [busy], Infra::LocalServers.new("/", {}, servers: [busy, free]).taken
  ensure
    server&.close
  end

  def test_the_servers_say_their_name_get_the_data_and_are_stopped
    Dir.mktmpdir do |root|
      out = StringIO.new
      Infra::LocalServers.new(root, { "CONTENTS_DIR" => "/data" }, servers: [["one", ".", ["sh", "-c", "echo $CONTENTS_DIR"], 1], ["three", ".", ["sh", "-c", "exit 3"], 2]], out: out).run
      assert_includes out.string, "one   | /data\n"
      assert_includes out.string, "three | ended (3)\n"
    end
  end
end
