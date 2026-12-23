# frozen_string_literal: true

require "socket"

module Infra
  # Gives the local apps their names (http://fotos.schnackenburg.localhost, infra.yaml `local_domain`): it listens on port 80, reads from the head of a
  # request which name was asked for, and passes the connection on to the port of that app, as it is (also live connections). Names that end in
  # `.localhost` lead to this machine by themselves, in the browser and in macOS: nothing is set up for them. macOS lets everybody listen on port 80,
  # but only on all addresses at once; so whoever does not come from this machine is turned away here.
  class LocalProxy
    class Error < StandardError; end

    HEAD = 64 * 1024 # bytes: a longer head of a request is none
    HEAD_END = "\r\n\r\n"

    # `ports`: name of the host => port of the app.
    def initialize(ports, port: 80)
      @ports = ports
      @port = port
      @sockets = []
    end

    def start
      @sockets = Socket.tcp_server_sockets(@port)
      @thread = Thread.new do
        Thread.current.report_on_exception = false
        Socket.accept_loop(@sockets) { |client, from| Thread.new { serve(client, from) } }
      end
      self
    rescue Errno::EADDRINUSE
      raise Error, "port #{@port} is in use by another program (lsof -nP -iTCP:#{@port} -sTCP:LISTEN)"
    rescue Errno::EACCES
      raise Error, "this system does not let you listen on port #{@port}"
    end

    def stop
      @thread&.kill
      @sockets.each(&:close)
    end

    # From this machine? `::ffff:127.0.0.1` is the IPv4 address on an IPv6 socket.
    def self.here?(address)
      return address.ipv4_loopback? if address.ipv4?

      address.ipv6_loopback? || (address.ipv6_v4mapped? && address.ipv6_to_ipv4.ipv4_loopback?)
    end

    private

    def serve(client, from)
      return unless self.class.here?(from)

      head = read_head(client) or return
      host = head[/^host:[ \t]*([^\s:]+)/i, 1].to_s.downcase
      port = @ports[host] or return answer(client, "404 Not Found", "#{host}: no app has this name. There are:\n\n#{@ports.keys.map { |name| "http://#{name}" }.join("\n")}\n")
      app = connect(port) or return answer(client, "502 Bad Gateway", "#{host}: the app on port #{port} does not answer (yet).\n")
      app.write(head)
      join(client, app)
    rescue SystemCallError, IOError
      nil # one side has gone
    ensure
      app&.close
      client.close
    end

    # The head of the first request and what came with it. The others on the same connection are for the same name: browsers keep one per name.
    def read_head(client)
      head = +"".b
      head << client.readpartial(16_384) until head.include?(HEAD_END) || head.size > HEAD
      head if head.include?(HEAD_END)
    end

    # Some servers listen on one of the two addresses of this machine only.
    def connect(port)
      %w[127.0.0.1 ::1].each do |address|
        return Socket.tcp(address, port, connect_timeout: 2)
      rescue SystemCallError
        next
      end
      nil
    end

    # Both directions at once, until both are at their end.
    def join(client, app)
      back = Thread.new { pass(app, client) }
      pass(client, app)
      back.join
    end

    def pass(from, to)
      IO.copy_stream(from, to)
    rescue SystemCallError, IOError
      nil
    ensure
      begin
        to.close_write
      rescue SystemCallError, IOError
        nil
      end
    end

    def answer(client, status, text)
      client.write("HTTP/1.1 #{status}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: #{text.bytesize}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n#{text}")
    end
  end
end
