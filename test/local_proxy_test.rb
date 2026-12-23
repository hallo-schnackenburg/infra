# frozen_string_literal: true

require_relative "test_helper"
require "net/http"

# The names of the local apps (bin/infra local): one port for all, the name in the request decides.
class LocalProxyTest < Minitest::Test
  # An app that says its name, the path and what was sent to it.
  def app(name, address = "127.0.0.1")
    server = TCPServer.new(address, 0)
    @threads << Thread.new do
      loop do
        Thread.new(server.accept) do |client|
          head = +""
          head << client.readpartial(1024) until head.include?("\r\n\r\n")
          head, body = head.split("\r\n\r\n", 2)
          size = head[/content-length: (\d+)/i, 1].to_i
          body << client.readpartial(1024) while body.size < size
          text = "#{name} #{head[/\A\S+ \S+/]} #{body.size}"
          client.write("HTTP/1.1 200 OK\r\nContent-Length: #{text.size}\r\nConnection: close\r\n\r\n#{text}")
          client.close
        end
      end
    end
    server.addr[1]
  end

  def setup
    @threads = []
    @closed = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
    @port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }
    @live = TCPServer.new("127.0.0.1", 0)
    @proxy = Infra::LocalProxy.new({ "one.test.localhost" => app("one"), "two.test.localhost" => app("two", "::1"), "off.test.localhost" => @closed, "live.test.localhost" => @live.addr[1] }, port: @port).start
  end

  def teardown
    @proxy.stop
    @threads.each(&:kill)
  end

  def ask(host, path = "/", body: nil)
    request = body ? Net::HTTP::Post.new(path) : Net::HTTP::Get.new(path)
    request["Host"] = host
    request.body = body if body
    Net::HTTP.start("127.0.0.1", @port) { |http| http.request(request) }
  end

  def test_the_name_decides_which_app_answers
    assert_equal "one GET /a?b=1 0", ask("one.test.localhost", "/a?b=1").body
    assert_equal "two GET / 0", ask("TWO.test.localhost:80").body
  end

  def test_what_is_sent_gets_there_whole
    assert_equal "one POST / 300000", ask("one.test.localhost", body: "x" * 300_000).body
  end

  def test_an_unknown_name_gets_the_list_and_an_app_that_is_off_is_named
    unknown = ask("nix.test.localhost")
    assert_equal ["404", true], [unknown.code, unknown.body.include?("http://one.test.localhost\n")]
    off = ask("off.test.localhost")
    assert_equal ["502", true], [off.code, off.body.include?(@closed.to_s)]
  end

  # The live connection of the editor: both sides speak whenever they like.
  def test_a_connection_stays_open_in_both_directions
    client = TCPSocket.new("127.0.0.1", @port)
    client.write("GET /api/live HTTP/1.1\r\nHost: live.test.localhost\r\nUpgrade: websocket\r\n\r\n")
    server = @live.accept
    assert_includes server.readpartial(1024), "Upgrade: websocket"
    server.write("from the app")
    assert_equal "from the app", client.readpartial(1024)
    client.write("from the browser")
    assert_equal "from the browser", server.readpartial(1024)
  ensure
    [client, server].compact.each(&:close)
  end

  def test_only_this_machine_is_let_in
    here = ->(ip) { Infra::LocalProxy.here?(Addrinfo.tcp(ip, 80)) }
    assert_equal [true, true, true], ["127.0.0.1", "::1", "::ffff:127.0.0.1"].map(&here)
    assert_equal [false, false, false], ["192.168.1.20", "fe80::1", "::ffff:192.168.1.20"].map(&here)
  end

  def test_a_port_in_use_is_said
    error = assert_raises(Infra::LocalProxy::Error) { Infra::LocalProxy.new({}, port: @port).start }
    assert_includes error.message, @port.to_s
  end

  def test_the_names_come_from_infra_yaml
    local = Infra::Local.new(Infra::Config.load, "/", "sven", github: nil)
    assert_equal 5174, local.hosts["editor.schnackenburg.localhost"]
    assert_equal 4001, local.hosts["fotos.schnackenburg.localhost"]
    assert_equal %w[id editor website photos calendar news], local.urls.keys
    assert_equal local.urls["id"], local.site_env["ID_BASE_URL"]
  end
end
