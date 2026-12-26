# frozen_string_literal: true

require_relative 'test_helper'
require 'socket'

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
