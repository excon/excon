# frozen_string_literal: true

require_relative '../test_helper'
require 'stringio'
require 'zlib'

# Decompress (a default middleware) asks for compressed responses by setting
# Accept-Encoding, then decodes a gzip or deflate body and removes that
# encoding from Content-Encoding. It leaves the response alone when the last
# encoding applied is one it doesn't know, or when a :response_block is used.
# A decoded body larger than :decompression_limit (64 MiB by default, nil for
# no limit) is rejected.
#
# The server's /echo/content-encoded returns the request body encoded with
# the last of gzip, deflate or deflate-raw it finds in Accept-Encoding (or
# unencoded if none). Content-Encoding-Pre and Content-Encoding-Post request
# headers add an encoding before or after that one, as if the server had
# applied it too. Content-Encoding-Sent reports the Content-Encoding the
# server sent, before the client changed it.
class DecompressTest < Minitest::Test
  include TestServer
  include WithoutProxyEnv

  test_server :exec, 'good_ipv4.rb'

  def content_encoded(**params)
    Excon.post('http://127.0.0.1:9292/echo/content-encoded', body: 'hello world', **params)
  end

  def gunzip(data)
    Zlib::GzipReader.new(StringIO.new(data)).read
  end

  def test_gzip_body_is_decompressed
    response = content_encoded(headers: { 'Accept-Encoding' => 'gzip, deflate;q=0' })

    assert_equal 'gzip', response.headers['Content-Encoding-Sent']
    assert_equal '', response.headers['Content-Encoding']
    assert_equal 'hello world', response.body
  end

  def test_empty_gzip_body_is_left_empty
    # without an Accept-Encoding, Decompress asks for 'deflate, gzip'
    response = content_encoded(body: '')

    assert_equal 'gzip', response.headers['Content-Encoding-Sent']
    assert_equal '', response.body
  end

  def test_deflate_body_is_decompressed
    response = content_encoded(headers: { 'Accept-Encoding' => 'gzip;q=0, deflate' })

    assert_equal 'deflate', response.headers['Content-Encoding-Sent']
    assert_equal '', response.headers['Content-Encoding']
    assert_equal 'hello world', response.body
  end

  def test_raw_deflate_body_is_decompressed
    # the server labels raw deflate (no zlib header) as plain deflate
    response = content_encoded(headers: { 'Accept-Encoding' => 'deflate-raw' })

    assert_equal 'deflate', response.headers['Content-Encoding-Sent']
    assert_equal '', response.headers['Content-Encoding']
    assert_equal 'hello world', response.body
  end

  # Errors raised while handling a response reach the caller wrapped in
  # Excon::Error::Socket, with the original as socket_error.
  def assert_over_decompression_limit(limit, &)
    error = assert_raises(Excon::Error::Socket, &)

    assert_instance_of Excon::Error::ResponseParse, error.socket_error
    assert_match "decompressed response exceeds #{limit}-byte decompression_limit", error.message
  end

  def test_gzip_over_decompression_limit_is_rejected
    assert_over_decompression_limit(4) do
      content_encoded(headers: { 'Accept-Encoding' => 'gzip' }, decompression_limit: 4)
    end
  end

  def test_deflate_over_decompression_limit_is_rejected
    assert_over_decompression_limit(4) do
      content_encoded(headers: { 'Accept-Encoding' => 'deflate' }, decompression_limit: 4)
    end
  end

  def test_raw_deflate_over_decompression_limit_is_rejected
    # raw deflate fails as zlib first, then is retried as raw: both are limited
    assert_over_decompression_limit(4) do
      content_encoded(headers: { 'Accept-Encoding' => 'deflate-raw' }, decompression_limit: 4)
    end
  end

  def test_body_at_decompression_limit_is_decompressed
    response = content_encoded(decompression_limit: 'hello world'.bytesize)

    assert_equal 'hello world', response.body
  end

  def test_nil_decompression_limit_is_unlimited
    response = content_encoded(decompression_limit: nil)

    assert_equal 'hello world', response.body
  end

  def test_invalid_decompression_limit_is_rejected
    error = assert_raises(Excon::Error::Socket) do
      content_encoded(decompression_limit: '64MB')
    end

    assert_instance_of Excon::Error::InvalidParameter, error.socket_error
    assert_match 'decompression_limit must be a non-negative integer or nil', error.message
  end

  def test_only_the_last_encoding_is_removed
    response = content_encoded(
      headers: { 'Accept-Encoding' => 'gzip, deflate;q=0', 'Content-Encoding-Pre' => 'other' }
    )

    assert_equal 'other, gzip', response.headers['Content-Encoding-Sent']
    assert_equal 'other', response.headers['Content-Encoding']
    assert_equal 'hello world', response.body
  end

  def test_unknown_last_encoding_is_left_alone
    response = content_encoded(
      headers: { 'Accept-Encoding' => 'gzip, deflate;q=0', 'Content-Encoding-Post' => 'other' }
    )

    assert_equal 'gzip, other', response.headers['Content-Encoding-Sent']
    assert_equal 'gzip, other', response.headers['Content-Encoding']
    # 'other' is a made-up encoding, so the body is only gzipped
    assert_equal 'hello world', gunzip(response.body)
  end

  def test_response_block_gets_the_body_undecompressed
    chunks = []
    response = content_encoded(
      headers: { 'Accept-Encoding' => 'gzip' },
      response_block: ->(chunk, _remaining, _total) { chunks << chunk }
    )

    assert_equal 'gzip', response.headers['Content-Encoding-Sent']
    assert_equal 'gzip', response.headers['Content-Encoding']
    assert_equal 'hello world', gunzip(chunks.join)
  end

  # /echo/request returns the request it received, Marshal-dumped.
  def echoed_request(data)
    Marshal.load(data) # rubocop:disable Security/MarshalLoad -- from our own fixture server
  end

  def middlewares_setting_plain_accept_encoding
    middleware = Class.new(Excon::Middleware::Base) do
      def request_call(datum)
        datum[:headers] = { 'accept-encoding' => 'identity' }
        super
      end
    end
    middlewares = Excon.defaults[:middlewares].dup
    middlewares.insert(middlewares.index(Excon::Middleware::Decompress), middleware)
  end

  def test_adds_accept_encoding
    response = Excon.post('http://127.0.0.1:9292/echo/request', body: 'hello world')
    request = echoed_request(response.body)

    assert_equal 'deflate, gzip', request[:headers]['Accept-Encoding']
  end

  def test_plain_hash_accept_encoding_from_an_earlier_middleware_is_kept
    response = Excon.post(
      'http://127.0.0.1:9292/echo/request',
      body: 'hello world',
      middlewares: middlewares_setting_plain_accept_encoding
    )
    request = echoed_request(response.body)

    assert_equal 'identity', request[:headers]['accept-encoding']
    assert_nil request[:headers]['Accept-Encoding']
  end

  def test_does_not_add_accept_encoding_with_a_response_block
    chunks = []
    Excon.post(
      'http://127.0.0.1:9292/echo/request',
      body: 'hello world',
      response_block: ->(chunk, _remaining, _total) { chunks << chunk }
    )
    request = echoed_request(chunks.join)

    assert_nil request[:headers]['Accept-Encoding']
  end
end

class DecompressStubTest < Minitest::Test
  def teardown
    Excon.stubs.clear
    super
  end

  def test_empty_content_encoding_leaves_body_alone
    Excon.stub({ method: :get }, { body: 'body', headers: { 'Content-Encoding' => '' }, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get)

    assert_equal 'body', response.body
  end

  def test_symbol_content_encoding_is_decompressed
    Excon.stub({ method: :get }, { body: Zlib.gzip('body'), headers: { 'Content-Encoding': 'gzip' }, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get)

    assert_equal 'body', response.body
  end

  def test_gzipped_empty_body_is_decompressed
    # a server that compresses every response sends a gzip header and footer
    # around no data
    Excon.stub({ method: :get }, { body: Zlib.gzip(''), headers: { 'Content-Encoding' => 'gzip' }, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get)

    assert_equal '', response.body
    assert_equal '', response.headers['Content-Encoding']
  end

  def test_concatenated_gzip_members_are_decompressed
    body = Zlib.gzip('hello') + Zlib.gzip('') + Zlib.gzip(' world')
    Excon.stub({ method: :get }, { body: body, headers: { 'Content-Encoding' => 'gzip' }, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get, decompression_limit: 11)

    assert_equal 'hello world', response.body
    assert_equal '', response.headers['Content-Encoding']
  end

  def test_gzip_members_in_a_utf8_tagged_body
    body = (Zlib.gzip('hello') + Zlib.gzip(' world')).force_encoding(Encoding::UTF_8)
    Excon.stub({ method: :get }, { body: body, headers: { 'Content-Encoding' => 'gzip' }, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get)

    assert_equal 'hello world', response.body
  end

  def test_gzip_limit_applies_across_members
    body = Zlib.gzip('hello') + Zlib.gzip(' world')
    Excon.stub({ method: :get }, { body: body, headers: { 'Content-Encoding' => 'gzip' }, status: 200 })

    error = assert_raises(Excon::Error::Socket) do
      Excon.new('http://example.com', mock: true).request(method: :get, decompression_limit: 10)
    end
    assert_instance_of Excon::Error::ResponseParse, error.socket_error
  end

  def test_gzip_members_without_a_limit
    # without a limit, GzipReader returns text in the default external encoding
    # rather than binary, so use non-ASCII text to check the members still join
    body = Zlib.gzip('héllo') + Zlib.gzip(' wörld')
    Excon.stub({ method: :get }, { body: body, headers: { 'Content-Encoding' => 'gzip' }, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get, decompression_limit: nil)

    assert_equal 'héllo wörld'.b, response.body.b
  end

  def test_data_after_the_last_gzip_member_is_ignored
    body = Zlib.gzip('hello') + ("\0" * 20)
    Excon.stub({ method: :get }, { body: body, headers: { 'Content-Encoding' => 'gzip' }, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get)

    assert_equal 'hello', response.body
  end

  def test_deflate_body_that_ends_early_is_rejected
    assert_ends_early(Zlib.deflate('hello world')[0, 8])
  end

  def test_raw_deflate_body_that_ends_early_is_rejected
    assert_ends_early(Zlib::Deflate.new(nil, -Zlib::MAX_WBITS).deflate('hello world', Zlib::FINISH)[0, 8])
  end

  def assert_ends_early(body)
    Excon.stub({ method: :get }, { body: body, headers: { 'Content-Encoding' => 'deflate' }, status: 200 })

    error = assert_raises(Excon::Error::Socket) do
      Excon.new('http://example.com', mock: true).request(method: :get)
    end

    assert_instance_of Zlib::BufError, error.socket_error
  end

  def test_gzip_after_an_empty_content_encoding_is_decompressed
    # an empty Content-Encoding header followed by a gzip one, as excon merges them
    headers = { 'Content-Encoding' => ', gzip' }
    Excon.stub({ method: :get }, { body: Zlib.gzip('hello world'), headers: headers, status: 200 })

    response = Excon.new('http://example.com', mock: true).request(method: :get)

    assert_equal '', response.headers['Content-Encoding']
    assert_equal 'hello world', response.body
  end

  # gzip of `size` bytes of 'A', written in chunks so the plain body is never
  # held in memory at once
  def gzipped_as(size)
    io = StringIO.new(''.b)
    writer = Zlib::GzipWriter.new(io)
    chunk = 'A' * (1024 * 1024)
    (size / chunk.bytesize).times { writer.write(chunk) }
    writer.write('A' * (size % chunk.bytesize))
    writer.close
    io.string
  end

  def test_default_decompression_limit_rejects_a_larger_body
    limit = Excon::DEFAULT_DECOMPRESSION_LIMIT
    body = gzipped_as(limit + 1)
    Excon.stub({ method: :get }, { body: body, headers: { 'Content-Encoding' => 'gzip' }, status: 200 })

    error = assert_raises(Excon::Error::Socket) do
      Excon.new('http://example.com', mock: true).request(method: :get)
    end

    assert_instance_of Excon::Error::ResponseParse, error.socket_error
    assert_match "decompressed response exceeds #{limit}-byte decompression_limit", error.message
  end
end
