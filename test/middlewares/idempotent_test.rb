# frozen_string_literal: true

require_relative '../test_helper'
require 'socket'
require 'zlib'

# The Idempotent middleware retries a request marked :idempotent when it
# fails with one of :retry_errors (by default, socket errors among others).
# :retry_limit (default 4) counts every attempt, including the first, so a
# request that fails :retry_limit times raises the last error.
#
# Each test stubs a request that fails a given number of times and then
# succeeds, and checks the outcome and how many attempts were made.
module IdempotentTestHelpers
  def setup
    @connection = Excon.new('http://127.0.0.1:9292', mock: true)
    @attempts = 0
  end

  def teardown
    Excon.stubs.clear
  end

  private

  # Stubs GET to fail the first `failures` times, raising a socket error
  # unless a block raising something else is given, and then succeed.
  def stub_failures(failures, &raise_error)
    raise_error ||= -> { raise Excon::Error::Socket, Exception.new('Mock Error') }
    Excon.stub({ method: :get }) do |params|
      @attempts += 1
      raise_error.call if @attempts <= failures

      { body: params[:body], headers: params[:headers], status: 200 }
    end
  end
end

# :retry_limit given per request, or left at its default.
class IdempotentRetryLimitTest < Minitest::Test
  include IdempotentTestHelpers

  def test_non_idempotent_request_is_not_retried
    stub_failures(3)

    assert_raises(Excon::Error::Socket) do
      @connection.request(method: :get, path: '/some-path')
    end
    assert_equal 1, @attempts
  end

  def test_succeeds_within_default_retry_limit
    stub_failures(3)

    response = @connection.request(method: :get, idempotent: true, path: '/some-path')

    assert_equal 200, response.status
    assert_equal 4, @attempts
  end

  def test_raises_after_default_retry_limit
    stub_failures(5)

    assert_raises(Excon::Error::Socket) do
      @connection.request(method: :get, idempotent: true, path: '/some-path')
    end
    assert_equal 4, @attempts
  end

  def test_succeeds_within_lowered_retry_limit
    stub_failures(1)

    response = @connection.request(method: :get, idempotent: true, path: '/some-path', retry_limit: 2)

    assert_equal 200, response.status
    assert_equal 2, @attempts
  end

  def test_raises_after_lowered_retry_limit
    stub_failures(3)

    assert_raises(Excon::Error::Socket) do
      @connection.request(method: :get, idempotent: true, path: '/some-path', retry_limit: 2)
    end
    assert_equal 2, @attempts
  end

  def test_succeeds_within_raised_retry_limit
    stub_failures(5)

    response = @connection.request(method: :get, idempotent: true, path: '/some-path', retry_limit: 8)

    assert_equal 200, response.status
    assert_equal 6, @attempts
  end

  def test_raises_after_raised_retry_limit
    stub_failures(9)

    assert_raises(Excon::Error::Socket) do
      @connection.request(method: :get, idempotent: true, path: '/some-path', retry_limit: 8)
    end
    assert_equal 8, @attempts
  end
end

# :retry_limit and :retry_interval set on the connection.
class IdempotentConnectionDefaultsTest < Minitest::Test
  include IdempotentTestHelpers

  def test_succeeds_within_retry_limit_set_on_connection
    stub_failures(5)
    connection = Excon.new('http://127.0.0.1:9292', mock: true, retry_limit: 6)

    response = connection.request(method: :get, idempotent: true, path: '/some-path')

    assert_equal 200, response.status
    assert_equal 6, @attempts
  end

  def test_succeeds_within_retry_limit_and_interval_set_on_connection
    stub_failures(2)
    # A short :retry_interval keeps the test fast.
    connection = Excon.new('http://127.0.0.1:9292', mock: true, retry_limit: 3, retry_interval: 0.1)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = connection.request(method: :get, idempotent: true, path: '/some-path')
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal 200, response.status
    assert_equal 3, @attempts
    assert_operator elapsed, :>=, 0.2 # slept before each of the 2 retries
  end

  def test_raises_after_retry_limit_and_interval_set_on_connection
    stub_failures(2)
    connection = Excon.new('http://127.0.0.1:9292', mock: true, retry_limit: 2, retry_interval: 0.1)

    assert_raises(Excon::Error::Socket) do
      connection.request(method: :get, idempotent: true, path: '/some-path')
    end
    assert_equal 2, @attempts
  end
end

# Which errors are retried.
class IdempotentRetryErrorsTest < Minitest::Test
  include IdempotentTestHelpers

  def test_retries_custom_retry_errors
    stub_failures(3) { raise 'oops' }

    response = @connection.request(method: :get, idempotent: true, retry_errors: [RuntimeError], path: '/some-path')

    assert_equal 200, response.status
    assert_equal 4, @attempts
  end

  def test_raises_custom_retry_error_after_retry_limit
    stub_failures(5) { raise 'oops' }

    error = assert_raises(RuntimeError) do
      @connection.request(method: :get, idempotent: true, retry_errors: [RuntimeError], path: '/some-path')
    end
    assert_equal 'oops', error.message
    assert_equal 4, @attempts
  end

  def test_custom_retry_errors_replace_the_defaults
    stub_failures(1)

    # Socket errors are retried by default, but not once :retry_errors is set.
    assert_raises(Excon::Error::Socket) do
      @connection.request(method: :get, idempotent: true, retry_errors: [RuntimeError], path: '/some-path')
    end
    assert_equal 1, @attempts
  end
end

# A response that can't be decoded raises a socket error like any other, but
# is only retried when a dropped connection could be the cause.
class IdempotentUndecodableResponseTest < Minitest::Test
  include IdempotentTestHelpers

  GZIPPED = Zlib.gzip('hello world')

  # Stubs GET to answer with each of the bodies in turn, labelled as encoded.
  def stub_bodies(*bodies, encoding: 'gzip')
    Excon.stub({ method: :get }) do
      @attempts += 1
      { body: bodies.fetch(@attempts - 1).dup, headers: { 'Content-Encoding' => encoding }, status: 200 }
    end
  end

  def assert_not_retried(socket_error, **params)
    error = assert_raises(Excon::Error::Socket) do
      @connection.request(method: :get, idempotent: true, path: '/some-path', **params)
    end
    assert_instance_of socket_error, error.socket_error
    assert_equal 1, @attempts
  end

  def test_corrupt_gzip_data_is_not_retried
    stub_bodies("\x1f\x8b\x08\x00not really gzip".b, GZIPPED)

    assert_not_retried(Zlib::DataError)
  end

  def test_gzip_checksum_mismatch_is_not_retried
    corrupt = GZIPPED.dup
    corrupt.setbyte(-8, corrupt.getbyte(-8) ^ 1) # the CRC32 starts 8 bytes from the end
    stub_bodies(corrupt, GZIPPED)

    assert_not_retried(Zlib::GzipFile::CRCError)
  end

  def test_gzip_length_mismatch_is_not_retried
    corrupt = GZIPPED.dup
    corrupt.setbyte(-4, corrupt.getbyte(-4) ^ 1) # the length is the last 4 bytes
    stub_bodies(corrupt, GZIPPED)

    assert_not_retried(Zlib::GzipFile::LengthError)
  end

  def test_corrupt_deflate_data_is_not_retried
    stub_bodies('not really deflate', Zlib.deflate('hello world'), encoding: 'deflate')

    assert_not_retried(Zlib::DataError)
  end

  def test_body_over_decompression_limit_is_not_retried
    stub_bodies(GZIPPED, GZIPPED)

    assert_not_retried(Excon::Error::ResponseParse, decompression_limit: 4)
  end

  def test_gzip_body_that_ends_early_is_retried
    # cut off in the header, the data and the checksum
    stub_bodies(GZIPPED[0, 5], GZIPPED[0, 15], GZIPPED[0...-3], GZIPPED)

    response = @connection.request(method: :get, idempotent: true, path: '/some-path')

    assert_equal 'hello world', response.body
    assert_equal 4, @attempts
  end

  def test_deflate_body_that_ends_early_is_retried
    deflated = Zlib.deflate('hello world')
    # cut off in the header, the data and the checksum
    stub_bodies(deflated[0, 1], deflated[0, 8], deflated[0...-3], deflated, encoding: 'deflate')

    response = @connection.request(method: :get, idempotent: true, path: '/some-path')

    assert_equal 'hello world', response.body
    assert_equal 4, @attempts
  end
end

# A malformed header is not retried, but a header cut off by a dropped
# connection is, whether or not the socket is :nonblock.
class IdempotentHeaderErrorTest < Minitest::Test
  include WithoutProxyEnv

  COMPLETE = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
  MALFORMED = "HTTP/1.1 200 OK\r\nBad-Header\r\n\r\n" # no ':'
  CUT_OFF_HEADER = "HTTP/1.1 200 OK\r\nContent-Le"
  CUT_OFF_TRAILER = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\nTrai"

  def test_malformed_header_is_not_retried
    [true, false].each do |nonblock|
      error = nil
      requests = serve(MALFORMED, COMPLETE) do |url|
        error = assert_raises(Excon::Error::Socket) { Excon.get(url, idempotent: true, nonblock: nonblock) }
      end

      assert_instance_of Excon::Error::ResponseParse, error.socket_error
      assert_equal 1, requests, "nonblock: #{nonblock}"
    end
  end

  def test_header_cut_off_by_a_dropped_connection_is_retried
    assert_retried(CUT_OFF_HEADER)
  end

  def test_trailer_cut_off_by_a_dropped_connection_is_retried
    assert_retried(CUT_OFF_TRAILER)
  end

  private

  def assert_retried(cut_off)
    [true, false].each do |nonblock|
      requests = serve(cut_off, COMPLETE) do |url|
        assert_equal 'ok', Excon.get(url, idempotent: true, nonblock: nonblock).body
      end

      assert_equal 2, requests, "nonblock: #{nonblock}"
    end
  end

  # Runs a server that answers each connection with the next of the responses
  # and closes it. Yields its URL and returns how many requests it received.
  def serve(*responses)
    requests = 0
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      responses.each do |response|
        client = server.accept
        nil until client.gets == "\r\n" # read the whole request
        requests += 1
        client.write(response)
        client.close
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}/"
    requests
  ensure
    thread&.kill
    thread&.join
    server&.close
  end
end

# Request and response blocks are rewound before a retry.
class IdempotentRewindTest < Minitest::Test
  include IdempotentTestHelpers

  # A request or response block that records whether it was rewound.
  class RewindableBlock
    attr_reader :rewound

    def initialize
      @rewound = false
    end

    def call(_chunk); end

    def rewind
      @rewound = true
    end
  end

  def test_rewinds_request_block_before_retrying
    stub_failures(1)
    request_block = RewindableBlock.new

    @connection.request(
      method: :get, idempotent: true, path: '/some-path',
      request_block: request_block, retry_limit: 2
    )

    assert request_block.rewound
  end

  def test_rewinds_response_block_before_retrying
    stub_failures(1)
    response_block = RewindableBlock.new

    @connection.request(
      method: :get, idempotent: true, path: '/some-path',
      response_block: response_block, retry_limit: 2
    )

    assert response_block.rewound
  end
end
