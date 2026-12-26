# frozen_string_literal: true

require_relative 'test_helper'
require 'socket'

# A response with a "close" option in its Connection header is the last one on
# its connection. The header is a list (RFC 9110, 7.6.1), so "close" can come
# with other options.
#
# The fixture is a raw keep-alive server. It answers /close with the header
# lines the test passes to #connect and then closes the connection. The body of
# any response is the number of the TCP connection the request came in on.
class ConnectionCloseTest < Minitest::Test
  include WithoutProxyEnv

  def setup
    super
    @server = TCPServer.new('127.0.0.1', 0)
  end

  def teardown
    @thread&.kill
    @server.close
    super
  end

  def test_close
    assert_reconnects_after "Connection: close\r\n"
  end

  def test_close_with_other_options
    assert_reconnects_after "Connection: X-Foo, Close\r\n"
  end

  def test_close_with_a_space_before_the_comma
    assert_reconnects_after "Connection: close , X-Foo\r\n"
  end

  def test_close_in_a_repeated_header
    assert_reconnects_after "Connection: close\r\nConnection: X-Foo\r\n"
  end

  def test_close_with_other_options_in_the_last_pipelined_response
    connection = connect("Connection: close, X-Foo\r\n")

    responses = connection.requests([{ method: :get, path: '/a' }, { method: :get, path: '/close' }])

    assert_equal %w[1 1], responses.map(&:body)
    assert_equal '2', connection.get(path: '/b').body
  end

  def test_other_options_keep_the_connection
    connection = connect("Connection: close, X-Foo\r\n")

    # the server sends "Connection: Keep-Alive, X-Close" for this path
    assert_equal '1', connection.get(path: '/a').body
    assert_equal '1', connection.get(path: '/b').body
  end

  private

  def assert_reconnects_after(header)
    connection = connect(header)

    assert_equal '1', connection.get(path: '/close').body
    assert_equal '2', connection.get(path: '/a').body
  end

  def connect(close_header)
    @thread = Thread.new do
      (1..).each { |number| serve(@server.accept, number, close_header) }
    end

    Excon.new("http://127.0.0.1:#{@server.addr[1]}", persistent: true)
  end

  def serve(socket, number, close_header)
    while (request_line = socket.gets)
      nil until socket.gets == "\r\n"
      close = request_line.include?(' /close ')
      header = close ? close_header : "Connection: Keep-Alive, X-Close\r\n"
      socket.write("HTTP/1.1 200 OK\r\n#{header}Content-Length: 1\r\n\r\n#{number}")
      break if close
    end
  ensure
    socket.close
  end
end
