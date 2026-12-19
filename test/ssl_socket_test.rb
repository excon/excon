# frozen_string_literal: true

require_relative 'test_helper'
require 'io/wait'
require 'socket'

# When an SSL socket fails to open, Excon raises before the connection keeps
# the socket, so the socket must be closed then rather than left open until
# garbage collected. Each test runs a raw server that fails the connection
# and reports whether the client then closed its end: true if it read EOF
# within CLOSE_WAIT seconds, false if the socket stayed open.
class SSLSocketCloseOnFailureTest < Minitest::Test
  include WithoutProxyEnv

  CLOSE_WAIT = 2

  def setup
    @server = TCPServer.new('127.0.0.1', 0)
  end

  def teardown
    @server.close
  end

  def test_socket_is_closed_when_proxy_refuses_connect
    closed = serve do |client|
      read_request(client)
      client.write("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n")
    end

    assert_raises(Excon::Error::ProxyConnectionError) do
      Excon.get('https://127.0.0.1:9443/', proxy: "http://127.0.0.1:#{@server.addr[1]}")
    end
    assert closed.value, 'socket to the proxy was left open'
  end

  def test_socket_is_closed_when_tls_handshake_fails
    # answering the ClientHello with plain text fails the handshake
    closed = serve { |client| client.write("not tls\r\n") }

    assert_raises(Excon::Error::Socket) do
      Excon.get("https://127.0.0.1:#{@server.addr[1]}/")
    end
    assert closed.value, 'socket to the server was left open'
  end

  private

  # accepts one connection, yields it, then waits for the client to close it
  def serve
    Thread.new do
      client = @server.accept
      yield client
      closed_by_peer?(client)
    ensure
      client&.close
    end
  end

  def read_request(client)
    request = +''
    request << client.readpartial(4096) until request.include?("\r\n\r\n")
  end

  # true once the client closes (reads past any data it sent hit EOF), false
  # if it has not within CLOSE_WAIT seconds
  def closed_by_peer?(client)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + CLOSE_WAIT
    while client.wait_readable([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
      return true if client.read_nonblock(4096, exception: false).nil?
    end
    false
  rescue Errno::ECONNRESET
    true
  end
end
