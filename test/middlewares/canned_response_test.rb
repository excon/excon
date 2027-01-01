# frozen_string_literal: true

require_relative '../test_helper'

# A middleware can answer a request itself by setting params[:response] in
# request_call; excon then skips the network (so the host need not exist).
# These tests check excon doesn't mutate the body the middleware hands over.
class CannedResponseTest < Minitest::Test
  def setup
    @canned_body = +'canned'
    canned_body = @canned_body
    @middleware = Class.new(Excon::Middleware::Base) do
      define_method :request_call do |params|
        params[:response] = { body: canned_body, headers: {}, status: 200 }
        super(params)
      end
    end
  end

  def test_returns_canned_body
    response = Excon.get(
      'http://some-host.com/some-path',
      middlewares: [@middleware] + Excon.defaults[:middlewares]
    )

    assert_equal 'canned', response.body
    assert_equal 'canned', @canned_body
  end

  def test_yields_canned_body_to_response_block_without_mutating_it
    body = +''
    Excon.get(
      'http://some-host.com/some-path',
      middlewares: [@middleware] + Excon.defaults[:middlewares],
      response_block: ->(chunk, _remaining, _total) { body << chunk }
    )

    assert_equal 'canned', body
    # excon slices chunks off a copy, leaving the middleware's string intact
    assert_equal 'canned', @canned_body
  end

  def test_middleware_reads_a_header_set_by_another_middleware_in_any_letter_case
    content_type = nil
    canned = Class.new(Excon::Middleware::Base) do
      define_method :request_call do |params|
        params[:response] = { body: '', headers: { 'Content-Type' => 'text/plain' }, status: 200 }
        super(params)
      end
    end
    reader = Class.new(Excon::Middleware::Base) do
      define_method :response_call do |datum|
        content_type = datum[:response][:headers]['content-type']
        super(datum)
      end
    end

    Excon.get('http://some-host.com/some-path', middlewares: [canned, reader] + Excon.defaults[:middlewares])

    assert_equal 'text/plain', content_type
  end

  def test_accepts_a_frozen_response_without_headers
    frozen = Class.new(Excon::Middleware::Base) do
      define_method :request_call do |params|
        params[:response] = { body: '', status: 200 }.freeze
        super(params)
      end
    end

    response = Excon.get('http://some-host.com/some-path', middlewares: [frozen] + Excon.defaults[:middlewares])

    assert_equal({}, response.headers)
  end

  def test_reused_response_with_excon_headers_is_decompressed_every_time
    headers = Excon::Headers.new.update('Content-Encoding' => 'gzip')
    canned = { body: Zlib.gzip('body'), headers: headers, status: 200 }
    reuser = Class.new(Excon::Middleware::Base) do
      define_method :request_call do |params|
        params[:response] = canned
        super(params)
      end
    end

    bodies = Array.new(2) do
      Excon.get('http://some-host.com/some-path', middlewares: [reuser] + Excon.defaults[:middlewares]).body
    end

    assert_equal %w[body body], bodies
    # Decompress edits a copy, leaving the middleware's headers intact
    assert_equal 'gzip', headers['Content-Encoding']
  end
end
