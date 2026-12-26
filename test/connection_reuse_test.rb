# frozen_string_literal: true

require_relative 'test_helper'
require 'socket'

# Before a request, excon checks that a persistent connection has nothing left
# to read and is still open. If not, it opens a new one.
#
# The fixture is a raw keep-alive server. It answers with 200 OK, the path and
# the number of the TCP connection the request came in on, e.g. '/a on 1'.
# After /extra it also sends EXTRA, a response to no request, in the same write,
# so that it has arrived once the response has. After /close it closes the
# connection, without a Connection: close header, and adds to @closed.
class ConnectionReuseTest < Minitest::Test
  include WithoutProxyEnv

  EXTRA = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nextra"

  def setup
    super
    @server = TCPServer.new('127.0.0.1', 0)
    @closed = Queue.new
  end

  def teardown
    @thread&.kill
    @server.close
    super
  end

  def test_connection_with_nothing_unread_is_kept
    connection = connect

    assert_equal ['/a on 1', '/b on 1'], get(connection, '/a', '/b')
  end

  def test_connection_with_nothing_unread_is_kept_with_blocking_reads
    connection = connect(nonblock: false)

    assert_equal ['/a on 1', '/b on 1'], get(connection, '/a', '/b')
  end

  def test_unread_data_is_not_read_as_the_next_response
    assert_equal ['/extra on 1', '/a on 2'], get(connect, '/extra', '/a')
  end

  def test_unread_data_is_not_read_as_the_next_response_with_blocking_reads
    assert_equal ['/extra on 1', '/a on 2'], get(connect(nonblock: false), '/extra', '/a')
  end

  def test_unread_data_is_not_read_as_a_pipelined_response
    connection = connect
    get(connection, '/extra')

    assert_equal ['/a on 2', '/b on 2'], pipeline(connection, '/a', '/b')
  end

  def test_pipelined_requests_share_a_kept_connection
    connection = connect
    get(connection, '/a')

    assert_equal ['/b on 1', '/c on 1'], pipeline(connection, '/b', '/c')
  end

  def test_connection_closed_by_the_server_is_replaced
    assert_replaced_after_close(connect)
  end

  def test_connection_closed_by_the_server_is_replaced_with_blocking_reads
    assert_replaced_after_close(connect(nonblock: false))
  end

  def test_tls_connection_with_nothing_unread_is_kept
    assert_equal ['/a on 1', '/b on 1'], get(connect_tls, '/a', '/b')
  end

  def test_unread_data_on_a_tls_connection_is_not_read_as_the_next_response
    assert_equal ['/extra on 1', '/a on 2'], get(connect_tls, '/extra', '/a')
  end

  def test_unread_data_on_a_tls_connection_is_not_read_with_blocking_reads
    assert_equal ['/extra on 1', '/a on 2'], get(connect_tls(nonblock: false), '/extra', '/a')
  end

  private

  def assert_replaced_after_close(connection)
    get(connection, '/close')
    @closed.pop(timeout: 5)

    # a POST isn't retried, so it would fail on the closed connection
    assert_equal '/a on 2', connection.post(path: '/a', body: '').body
  end

  def get(connection, *paths)
    paths.map { |path| connection.get(path: path).body }
  end

  def pipeline(connection, *paths)
    connection.requests(paths.map { |path| { method: :get, path: path } }).map(&:body)
  end

  # Starts the server, returning a persistent connection to it.
  def connect(**params)
    start(@server)
    Excon.new("http://127.0.0.1:#{@server.addr[1]}", persistent: true, read_timeout: 5, **params)
  end

  def connect_tls(**params)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = OpenSSL::X509::Certificate.new(File.read(data_path('127.0.0.1.cert.crt')))
    context.key = OpenSSL::PKey.read(File.read(data_path('127.0.0.1.cert.key')))
    start(OpenSSL::SSL::SSLServer.new(@server, context))
    Excon.new("https://127.0.0.1:#{@server.addr[1]}", persistent: true, read_timeout: 5,
                                                      ssl_ca_file: data_path('127.0.0.1.cert.crt'), **params)
  end

  def data_path(name)
    File.join(__dir__, 'fixtures', 'data', name)
  end

  def start(server)
    @thread = Thread.new do
      (1..).each do |number|
        Thread.new(server.accept) { |socket| serve(socket, number) }
      end
    end
  end

  def serve(socket, number)
    while (head = socket.gets("\r\n\r\n"))
      path = head.split[1]
      body = "#{path} on #{number}"
      response = "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
      response += EXTRA if path == '/extra'
      socket.write(response)
      break if path == '/close'
    end
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil # the client closed the connection
  ensure
    socket.close
    @closed << number
  end
end
