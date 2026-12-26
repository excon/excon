# frozen_string_literal: true

require_relative 'test_helper'
require 'io/wait'
require 'socket'

# When a socket fails to open, Excon raises before the connection keeps the
# socket, so the socket must be closed then rather than left open until
# garbage collected. Each test runs a raw server that fails the connection
# and reports whether the client then closed its end: true if it read EOF
# within CLOSE_WAIT seconds, false if the socket stayed open.
class ConnectFailureClosesSocketTest < Minitest::Test
  include WithoutProxyEnv

  CLOSE_WAIT = 2
  # a SOCKS5 reply with an unsupported version fails the handshake
  BAD_SOCKS5_GREETING_REPLY = "\x04\x00"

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

  def test_socket_is_closed_when_socks5_handshake_fails
    closed = serve do |client|
      client.readpartial(4096) # the client's greeting
      client.write(BAD_SOCKS5_GREETING_REPLY)
    end

    assert_raises(Excon::Error::SOCKS5Error) do
      Excon.get('http://127.0.0.1:9292/', socks5_proxy: "127.0.0.1:#{@server.addr[1]}")
    end
    assert closed.value, 'socket to the SOCKS5 proxy was left open'
  end

  def test_socket_is_closed_when_socks5_handshake_fails_for_https
    closed = serve do |client|
      client.readpartial(4096) # the client's greeting
      client.write(BAD_SOCKS5_GREETING_REPLY)
    end

    assert_raises(Excon::Error::SOCKS5Error) do
      Excon.get('https://127.0.0.1:9443/', socks5_proxy: "127.0.0.1:#{@server.addr[1]}")
    end
    assert closed.value, 'socket to the SOCKS5 proxy was left open'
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

# A connect that times out never reaches a server that could see the socket
# close, so these tests count the process's open sockets in /proc/self/fd
# instead (and are skipped where there is none). The server listens with a
# backlog of 0 and never accepts: once a first connection fills its queue,
# Linux drops further SYNs, so the next connect waits until it times out.
class ConnectTimeoutClosesSocketTest < Minitest::Test
  include WithoutProxyEnv

  def setup
    skip 'JRuby does not support Socket#listen' if RUBY_PLATFORM == 'java'
    skip 'needs /proc/self/fd to count open sockets' unless File.directory?('/proc/self/fd')

    @server = ::Socket.new(:INET, :STREAM)
    @server.bind(Addrinfo.tcp('127.0.0.1', 0))
    @server.listen(0)
    @filler = ::Socket.tcp('127.0.0.1', port)
    skip 'connects to a full backlog do not wait here' unless connect_waits?
  end

  def teardown
    @filler&.close
    @server&.close
  end

  def test_socket_is_closed_when_connect_times_out
    assert_no_socket_left_open do
      assert_raises(Excon::Error::Timeout) do
        Excon.get("http://127.0.0.1:#{port}/", connect_timeout: 0.2)
      end
    end
  end

  def test_socket_is_closed_when_connect_times_out_for_https
    assert_no_socket_left_open do
      assert_raises(Excon::Error::Timeout) do
        Excon.get("https://127.0.0.1:#{port}/", connect_timeout: 0.2)
      end
    end
  end

  private

  def port
    @server.local_address.ip_port
  end

  # whether a further connect, as Excon's will be, waits rather than completes
  def connect_waits?
    probe = ::Socket.new(:INET, :STREAM)
    probe.connect_nonblock(::Socket.sockaddr_in(port, '127.0.0.1'), exception: false)
    !probe.wait_writable(0.2)
  ensure
    probe&.close
  end

  def assert_no_socket_left_open
    GC.disable # so a leaked socket is not closed by garbage collection
    before = open_sockets
    yield
    assert_equal before, open_sockets, 'a socket was left open'
  ensure
    GC.enable
  end

  def open_sockets
    Dir.children('/proc/self/fd').count do |fd|
      File.readlink("/proc/self/fd/#{fd}").start_with?('socket:')
    rescue SystemCallError
      false
    end
  end
end
