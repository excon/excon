# frozen_string_literal: true

require_relative 'test_helper'
require 'socket'
require 'timeout'

# A server can send interim (1xx) responses before the final response to a
# request (RFC 9110, 15.2). The client has to read past them.
#
# The fixture is a raw server that answers each request on a connection with
# the next of the strings the test passes to #connect, then closes it.
class InformationalResponseTest < Minitest::Test
  include WithoutProxyEnv

  CONTINUE = "HTTP/1.1 100 Continue\r\n\r\n"
  EARLY_HINTS = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"
  FIRST = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst"
  SECOND = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond"

  def setup
    super
    @server = TCPServer.new('127.0.0.1', 0)
  end

  def teardown
    @thread&.kill
    @server.close
    super
  end

  def test_continue_is_skipped
    response = connect(CONTINUE + FIRST).put(body: 'x', headers: { 'Expect' => '100-continue' })

    assert_equal [200, 'first'], [response.status, response.body]
  end

  def test_headers_of_early_hints_are_not_in_the_final_response
    response = connect(EARLY_HINTS + FIRST).get

    assert_equal [200, 'first'], [response.status, response.body]
    assert_equal({ 'Content-Length' => '5' }, response.headers.to_h)
  end

  def test_several_interim_responses_are_skipped
    assert_equal 'first', connect(CONTINUE + EARLY_HINTS + EARLY_HINTS + FIRST).get.body
  end

  def test_interim_responses_are_skipped_with_blocking_reads
    assert_equal 'first', connect(EARLY_HINTS + FIRST, nonblock: false).get.body
  end

  def test_response_block_gets_only_the_final_body
    chunks = []
    connect(EARLY_HINTS + FIRST).get(response_block: ->(chunk, *) { chunks << chunk })

    assert_equal ['first'], chunks
  end

  def test_connection_can_be_used_again
    connection = connect(EARLY_HINTS + FIRST, SECOND, persistent: true)

    assert_equal %w[first second], [connection.get.body, connection.get.body]
  end

  def test_connection_can_be_used_again_after_head
    # a HEAD response has no body, whatever its Content-Length
    head = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"
    connection = connect(EARLY_HINTS + head, SECOND, persistent: true)

    assert_equal 200, connection.head.status
    assert_equal 'second', connection.get.body
  end

  def test_switching_protocols_is_final
    response = connect("HTTP/1.1 101 Switching Protocols\r\nUpgrade: foo\r\n\r\n").get

    assert_equal [101, 'foo'], [response.status, response.headers['Upgrade']]
  end

  private

  def connect(*responses, **params)
    @thread = Thread.new do
      socket = @server.accept
      responses.each do |response|
        read_request(socket)
        socket.write(response)
      end
      socket.close
    end

    Excon.new("http://127.0.0.1:#{@server.addr[1]}", params)
  end

  def read_request(socket)
    length = 0
    while (line = socket.gets) && line != "\r\n"
      length = line[/\d+/].to_i if line.match?(/\Acontent-length:/i)
    end
    socket.read(length)
  end
end

# 101 Switching Protocols is a 1xx response, so it has no message body and
# terminates at the blank line after its headers (RFC 9112, 6.3). Because the
# connection is no longer HTTP/1.1 afterwards, a persistent connection cannot
# be reused for further requests.
#
# The fixture is a raw keep-alive server. It answers /upgrade with the bytes
# the test passes to #connect and keeps the TCP connection open until the
# client closes it, and answers any other path with 200 OK, the path, and the
# number of the TCP connection it came in on, e.g. '/a on 1'.
class SwitchingProtocolsTest < Minitest::Test
  include WithoutProxyEnv

  SWITCHING = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: foo\r\nConnection: Upgrade\r\n\r\n"
  WITH_UPGRADED_BYTES = "#{SWITCHING}UPGRADED_FRAME_BYTES".freeze
  WITH_CONTENT_LENGTH = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: foo\r\nContent-Length: 10\r\n\r\n"

  def setup
    super
    @server = TCPServer.new('127.0.0.1', 0)
    @mutex = Mutex.new
    @client_threads = []
    @client_sockets = []
  end

  def teardown
    @thread&.kill
    @thread&.join(1)
    @mutex.synchronize do
      @client_sockets.each { |socket| socket.close unless socket.closed? }
      @client_threads.each(&:kill)
    end
    @client_threads.each { |thread| thread.join(1) }
    @server.close
    super
  end

  def test_switching_protocols_does_not_wait_for_the_connection_to_close
    response = connect(SWITCHING).get(path: '/upgrade')

    assert_equal [101, 'foo', ''], [response.status, response.headers['Upgrade'], response.body]
  end

  def test_switching_protocols_does_not_read_post_upgrade_bytes
    chunks = []
    response = connect(WITH_UPGRADED_BYTES).get(
      path: '/upgrade',
      response_block: ->(chunk, *) { chunks << chunk }
    )

    assert_equal [101, '', []], [response.status, response.body, chunks]
  end

  def test_switching_protocols_ignores_content_length
    response = connect(WITH_CONTENT_LENGTH).get(path: '/upgrade')

    assert_equal [101, ''], [response.status, response.body]
  end

  def test_switching_protocols_does_not_wait_with_blocking_reads
    response = Timeout.timeout(1) do
      connect(SWITCHING, nonblock: false).get(path: '/upgrade')
    end

    assert_equal [101, 'foo', ''], [response.status, response.headers['Upgrade'], response.body]
  end

  def test_persistent_connection_is_not_reused_after_switching_protocols
    connection = connect(SWITCHING, persistent: true)

    assert_equal 101, connection.get(path: '/upgrade').status
    assert_equal '/a on 2', connection.get(path: '/a').body
  end

  def test_pipelined_responses_after_switching_protocols_raise
    connection = connect(SWITCHING, persistent: true)

    error = assert_raises(Excon::Error::Socket) { pipeline(connection, '/upgrade', '/a') }

    assert_includes error.message, '101 response for path "/upgrade"'
    assert_equal '/b on 2', connection.get(path: '/b').body
  end

  def test_pipelined_switching_protocols_as_last_response_resets_connection
    connection = connect(SWITCHING, persistent: true)

    first, last = pipeline(connection, '/a', '/upgrade')

    assert_equal '/a on 1', first.body
    assert_equal 101, last.status
    assert_equal '/b on 2', connection.get(path: '/b').body
  end

  private

  def pipeline(connection, *paths)
    connection.requests(paths.map { |path| { method: :get, path: path } })
  end

  def connect(upgrade_response, **params)
    @thread = Thread.new do
      (1..).each { |number| track_client(@server.accept, number, upgrade_response) }
    end

    Excon.new("http://127.0.0.1:#{@server.addr[1]}", { read_timeout: 1 }.merge(params))
  end

  def track_client(socket, number, upgrade_response)
    thread = Thread.new(socket) { |client| serve(client, number, upgrade_response) }
    @mutex.synchronize do
      @client_sockets << socket
      @client_threads << thread
    end
  end

  def serve(socket, number, upgrade_response)
    while (head = socket.gets("\r\n\r\n"))
      path = head.split[1]
      return upgrade_connection(socket, upgrade_response) if path == '/upgrade'

      write_ok(socket, "#{path} on #{number}")
    end
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close unless socket.closed?
  end

  def upgrade_connection(socket, upgrade_response)
    socket.write(upgrade_response)
    socket.read
  end

  def write_ok(socket, body)
    socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
  end
end
