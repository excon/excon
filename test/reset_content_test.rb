# frozen_string_literal: true

require_relative 'test_helper'
require 'socket'

# excon doesn't read the body of a 205 (Reset Content) response. If one may
# have been sent, the connection can't be used again, or the body would be
# read as the response to the next request.
#
# The fixture is a raw keep-alive server. It answers /reset with the bytes the
# test passes to #connect, and any other path with 200 OK, the path and the
# number of the TCP connection it came in on, e.g. '/a on 1'. FORGED is a body
# that is itself a response, so 'forged' as a body means the 205's body was
# read as a response.
class ResetContentTest < Minitest::Test
  include WithoutProxyEnv

  FORGED = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nforged"

  WITH_LENGTH = "HTTP/1.1 205 Reset Content\r\nContent-Length: #{FORGED.bytesize}\r\n\r\n#{FORGED}".freeze
  CHUNKED = "HTTP/1.1 205 Reset Content\r\nTransfer-Encoding: chunked\r\n\r\n" \
            "#{FORGED.bytesize.to_s(16)}\r\n#{FORGED}\r\n0\r\n\r\n".freeze
  # Transfer-Encoding overrides Content-Length
  CHUNKED_WITH_ZERO_LENGTH = CHUNKED.sub("\r\n", "\r\nContent-Length: 0\r\n").freeze
  UNFRAMED = "HTTP/1.1 205 Reset Content\r\n\r\n#{FORGED}".freeze
  # Puma sends the length of a 205's body, but not the body
  LENGTH_WITHOUT_BODY = "HTTP/1.1 205 Reset Content\r\nContent-Length: 9\r\n\r\n"
  EMPTY = "HTTP/1.1 205 Reset Content\r\nContent-Length: 0\r\n\r\n"

  def setup
    super
    @server = TCPServer.new('127.0.0.1', 0)
  end

  def teardown
    @thread&.kill
    @server.close
    super
  end

  def test_body_with_content_length_is_not_read_as_the_next_response
    assert_reconnects_after WITH_LENGTH
  end

  def test_chunked_body_is_not_read_as_the_next_response
    assert_reconnects_after CHUNKED
  end

  def test_chunked_body_with_content_length_zero_is_not_read_as_the_next_response
    assert_reconnects_after CHUNKED_WITH_ZERO_LENGTH
  end

  def test_unframed_body_is_not_read_as_the_next_response
    assert_reconnects_after UNFRAMED
  end

  def test_does_not_wait_for_a_declared_body_that_is_not_sent
    assert_reconnects_after LENGTH_WITHOUT_BODY
  end

  def test_content_length_zero_keeps_the_connection
    connection = connect(EMPTY)

    assert_equal 205, connection.get(path: '/reset').status
    assert_equal '/a on 1', connection.get(path: '/a').body
  end

  def test_head_response_with_content_length_keeps_the_connection
    # a HEAD response has no body, whatever its Content-Length
    connection = connect(LENGTH_WITHOUT_BODY)

    assert_equal 205, connection.head(path: '/reset').status
    assert_equal '/a on 1', connection.get(path: '/a').body
  end

  def test_pipelined_responses_after_a_body_raise
    connection = connect(WITH_LENGTH)

    error = assert_raises(Excon::Error::Socket) { pipeline(connection, '/reset', '/a') }

    assert_includes error.message, '205 response for path "/reset"'
    # the connection was closed, so it still works
    assert_equal '/b on 2', connection.get(path: '/b').body
  end

  def test_pipelined_body_in_the_last_response_is_not_read_as_the_next_response
    connection = connect(WITH_LENGTH)

    first, last = pipeline(connection, '/a', '/reset')

    assert_equal '/a on 1', first.body
    assert_equal 205, last.status
    assert_equal '/b on 2', connection.get(path: '/b').body
  end

  def test_pipelined_content_length_zero_is_followed_by_the_other_responses
    first, last = pipeline(connect(EMPTY), '/reset', '/a')

    assert_equal 205, first.status
    assert_equal '/a on 1', last.body
  end

  private

  def assert_reconnects_after(reset_response)
    connection = connect(reset_response)
    response = connection.get(path: '/reset')

    assert_equal 205, response.status
    assert_equal '', response.body
    assert_equal '/a on 2', connection.get(path: '/a').body
  end

  def pipeline(connection, *paths)
    connection.requests(paths.map { |path| { method: :get, path: path } })
  end

  # Starts the server, returning a persistent connection to it.
  def connect(reset_response)
    @thread = Thread.new do
      (1..).each do |number|
        Thread.new(@server.accept) { |socket| serve(socket, number, reset_response) }
      end
    end
    Excon.new("http://127.0.0.1:#{@server.addr[1]}", persistent: true, read_timeout: 5)
  end

  def serve(socket, number, reset_response)
    while (head = socket.gets("\r\n\r\n"))
      path = head.split[1]
      body = "#{path} on #{number}"
      ok = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
      socket.write(path == '/reset' ? reset_response : ok)
    end
  rescue IOError, SystemCallError
    nil # the client closed the connection
  ensure
    socket.close
  end
end
