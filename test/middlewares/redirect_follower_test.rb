# frozen_string_literal: true

require_relative '../test_helper'

# RedirectFollower re-issues the request to the Location of a 301, 302, 303,
# 307 or 308 response, until it gets another status or runs out of redirects.
# These tests use stubs, so nothing listens on the port.
class RedirectFollowerTest < Minitest::Test
  include WithoutProxyEnv

  def teardown
    Excon.stubs.clear
    super
  end

  def get(path)
    Excon.get(
      'http://127.0.0.1:9292',
      path: path,
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      mock: true
    )
  end

  def stub_redirect(path, location)
    Excon.stub({ path: path }, { headers: { 'Location' => location }, body: path, status: 301 })
  end

  def stub_ok(path)
    Excon.stub({ path: path }, { body: path, status: 200 })
  end

  def test_follows_absolute_location
    stub_redirect('/old', 'http://127.0.0.1:9292/new')
    stub_ok('/new')

    assert_equal '/new', get('/old').body
  end

  def test_follows_symbol_location
    Excon.stub({ path: '/old' }, { headers: { Location: '/new' }, status: 301 })
    stub_ok('/new')

    assert_equal '/new', get('/old').body
  end

  def test_follows_location_after_a_middleware_replaces_the_headers_with_a_hash
    replacer = Class.new(Excon::Middleware::Base) do
      define_method :response_call do |datum|
        datum[:response][:headers] = datum[:response][:headers].to_h.transform_keys { |key| key.to_s.downcase }
        super(datum)
      end
    end
    stub_redirect('/old', '/new')
    stub_ok('/new')

    # the last middleware is the first to see the response
    response = Excon.get(
      'http://127.0.0.1:9292',
      path: '/old',
      mock: true,
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower, replacer]
    )

    assert_equal '/new', response.body
  end

  def test_follows_relative_location
    stub_redirect('/old', '/new')
    stub_ok('/new')

    assert_equal '/new', get('/old').body
  end

  def test_returns_redirect_with_an_empty_location
    # an empty Location names no other URI, so following it would re-request
    # the same path until the redirect limit ran out
    ['', '  '].each do |location|
      Excon.stubs.clear
      stub_redirect('/old', location)

      response = get('/old')

      assert_equal 301, response.status, "for Location #{location.inspect}"
      assert_equal '/old', response.body, "for Location #{location.inspect}"
    end
  end

  def test_returns_redirect_with_an_empty_location_for_a_post
    # following it would send a GET to the same path, which is not redirected
    Excon.stub({ method: :post, path: '/old' }, { headers: { 'Location' => '' }, body: 'redirect', status: 303 })
    Excon.stub({ method: :get, path: '/old' }, { body: 'followed', status: 200 })

    response = Excon.post(
      'http://127.0.0.1:9292',
      path: '/old',
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      mock: true
    )

    assert_equal 303, response.status
    assert_equal 'redirect', response.body
  end

  def test_follows_location_given_as_a_uri
    # a stub or middleware can supply a URI rather than a String
    stub_redirect('/old', URI('http://127.0.0.1:9292/new'))
    stub_ok('/new')

    assert_equal '/new', get('/old').body
  end

  def test_resolves_dot_segments_in_relative_location
    # ../bar/ is relative to /foo/baz/, so it resolves to /foo/bar/
    stub_redirect('/foo/baz/', '../bar/')
    stub_ok('/foo/bar/')

    assert_equal '/foo/bar/', get('/foo/baz/').body
  end

  def test_drops_content_headers_when_redirect_changes_method_to_get
    redirected = nil
    Excon.stub({ path: '/old' }, { headers: { 'Location' => '/new' }, status: 303 })
    Excon.stub({ path: '/new' }) do |params|
      redirected = params
      { body: 'new', status: 200 }
    end

    response = Excon.post(
      'http://127.0.0.1:9292',
      path: '/old',
      body: '{"a":1}',
      headers: { 'Content-Type' => 'application/json', 'Accept' => 'application/json' },
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      mock: true
    )

    assert_equal 'new', response.body
    assert_equal :get, redirected[:method]
    assert_nil redirected[:headers]['Content-Type']
    assert_equal 'application/json', redirected[:headers]['Accept']
  end

  def test_drops_request_block_when_redirect_changes_method_to_get
    [301, 302, 303].each do |status|
      redirected = follow_post_redirect(status, request_block: -> { '' })

      assert_equal :get, redirected[:method], "after a #{status}"
      refute redirected.key?(:request_block), "after a #{status}"
    end
  end

  def test_drops_transfer_encoding_when_redirect_changes_method_to_get
    [301, 302, 303].each do |status|
      redirected = follow_post_redirect(
        status,
        request_block: -> { '' },
        headers: { 'transfer-encoding' => 'chunked', 'Accept' => 'text/plain' }
      )

      assert_nil redirected[:headers]['transfer-encoding'], "after a #{status}"
      assert_equal 'text/plain', redirected[:headers]['Accept'], "after a #{status}"
    end
  end

  def test_keeps_request_block_and_transfer_encoding_when_redirect_keeps_method
    request_block = -> { '' }
    def request_block.rewind; end
    [307, 308].each do |status|
      redirected = follow_post_redirect(status, request_block: request_block,
                                                headers: { 'Transfer-Encoding' => 'chunked' })

      assert_equal :post, redirected[:method], "after a #{status}"
      assert_same request_block, redirected[:request_block], "after a #{status}"
      assert_equal 'chunked', redirected[:headers]['Transfer-Encoding'], "after a #{status}"
    end
  end

  def test_rewinds_request_block_when_redirect_keeps_method
    [307, 308].each do |status|
      rewinds = 0
      request_block = -> { '' }
      request_block.define_singleton_method(:rewind) { rewinds += 1 }

      follow_post_redirect(status, request_block: request_block)

      assert_equal 1, rewinds, "after a #{status}"
    end
  end

  def test_returns_redirect_when_request_block_cannot_be_rewound
    [307, 308].each do |status|
      redirected = silence_warnings { follow_post_redirect(status, request_block: -> { '' }) }

      assert_nil redirected, "after a #{status}"
    end
  end

  # A HEAD stays a HEAD on a 301, 302 or 303, so its block is sent again too
  def test_rewinds_request_block_when_head_is_redirected
    [301, 302, 303].each do |status|
      rewinds = 0
      request_block = -> { '' }
      request_block.define_singleton_method(:rewind) { rewinds += 1 }

      assert_equal :head, redirected_method(status, :head, request_block: request_block), "after a #{status}"
      assert_equal 1, rewinds, "after a #{status}"
    end
  end

  def test_returns_redirect_when_head_request_block_cannot_be_rewound
    [301, 302, 303].each do |status|
      method = silence_warnings { redirected_method(status, :head, request_block: -> { '' }) }

      assert_nil method, "after a #{status}"
    end
  end

  def test_leaves_request_block_alone_when_redirect_changes_method_to_get
    request_block = -> { '' }
    def request_block.rewind
      raise 'rewound'
    end

    assert_equal :get, follow_post_redirect(303, request_block: request_block)[:method]
  end

  def follow_post_redirect(status, **params)
    redirected = nil
    Excon.stubs.clear
    Excon.stub({ path: '/old' }, { headers: { 'Location' => '/new' }, status: status })
    Excon.stub({ path: '/new' }) do |req|
      redirected = req
      { status: 200 }
    end

    Excon.post(
      'http://127.0.0.1:9292',
      path: '/old',
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      mock: true,
      **params
    )

    redirected
  end

  def redirected_method(status, method, **params)
    redirected = nil
    Excon.stub({ path: '/old' }, { headers: { 'Location' => '/new' }, status: status })
    Excon.stub({ path: '/new' }) do |req|
      redirected = req
      { status: 200 }
    end

    Excon.new(
      'http://127.0.0.1:9292',
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      mock: true
    ).request(method: method, path: '/old', **params)

    redirected && redirected[:method]
  end

  def test_keeps_head_when_redirect_changes_other_methods_to_get
    [301, 302, 303].each do |status|
      assert_equal :head, redirected_method(status, :head), "after a #{status}"
    end
  end

  def test_keeps_head_given_as_uppercase_string
    # excon accepts the method as 'HEAD' as well as :head
    assert_equal 'head', redirected_method(303, 'HEAD').to_s.downcase
  end

  def test_changes_post_to_get_when_following_redirect
    [301, 302, 303].each do |status|
      assert_equal :get, redirected_method(status, :post), "after a #{status}"
    end
  end

  def redirected_headers(headers)
    redirected = nil
    stub_redirect('/old', '/new')
    Excon.stub({ path: '/new' }) do |params|
      redirected = params
      { body: 'new', status: 200 }
    end

    Excon.get(
      'http://127.0.0.1:9292',
      path: '/old',
      headers: headers,
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      mock: true
    )

    redirected[:headers]
  end

  def test_drops_sensitive_headers_when_following_redirect
    headers = redirected_headers(
      'Authorization' => 'Bearer secret', 'Cookie' => 'session=secret', 'Accept' => 'text/plain'
    )

    assert_nil headers['Authorization']
    assert_nil headers['Cookie']
    assert_equal 'text/plain', headers['Accept']
  end

  def test_drops_sensitive_headers_regardless_of_case_when_following_redirect
    headers = redirected_headers(
      'authorization' => 'Bearer secret', 'COOKIE' => 'session=secret', 'x-api-key' => 'secret'
    )

    # header names are case-insensitive, so any casing of a sensitive header must be dropped
    assert_nil headers['authorization']
    assert_nil headers['COOKIE']
    assert_nil headers['x-api-key']
  end

  def test_raises_on_redirect_loop
    stub_redirect('/old', 'http://127.0.0.1:9292/old')

    assert_raises(Excon::Errors::TooManyRedirects) { get('/old') }
  end

  def test_returns_redirect_without_location
    Excon.stub({ path: '/old' }, { body: 'no location', status: 302 })

    response = get('/old')

    assert_equal 302, response.status
    assert_equal 'no location', response.body
  end
end

# With :socket set, a redirect could reach the local service on that UNIX
# socket. These tests use stubs, so the socket doesn't exist: each request is
# recorded, and its :scheme and :socket say where it would have gone.
class RedirectFollowerUnixSocketTest < Minitest::Test
  include WithoutProxyEnv

  SOCKET = '/tmp/excon-redirect-test.sock'
  REMOTE = 'http://127.0.0.1:9292'

  def setup
    super
    @requests = []
  end

  def teardown
    Excon.stubs.clear
    super
  end

  def test_does_not_follow_remote_redirect_back_to_unix_socket
    [301, 302, 303, 307, 308].each do |status|
      @requests.clear
      stub_redirect('/start', "#{REMOTE}/hop", status)
      stub_redirect('/hop', 'unix:///admin', status)
      stub_ok('/admin')

      response = silence_warnings { post('unix:///start', socket: SOCKET) }

      assert_equal status, response.status
      assert_equal %w[/start /hop], paths, "after a #{status}"
    end
  end

  def test_does_not_follow_redirect_to_unix_socket_when_first_request_is_http
    stub_redirect('/hop', 'unix:///admin')
    stub_ok('/admin')

    response = silence_warnings { post("#{REMOTE}/hop", socket: SOCKET) }

    assert_equal 302, response.status
    assert_equal %w[/hop], paths
  end

  # Dropping :socket from the request isn't enough here, as every new
  # connection gets it from the defaults again
  def test_does_not_follow_remote_redirect_to_unix_socket_from_defaults
    defaults = Excon.defaults
    Excon.defaults = defaults.merge(socket: SOCKET)
    stub_redirect('/start', "#{REMOTE}/hop")
    stub_redirect('/hop', 'unix:///admin')
    stub_ok('/admin')

    response = silence_warnings { post('unix:///start') }

    assert_equal 302, response.status
    assert_equal %w[/start /hop], paths
  ensure
    Excon.defaults = defaults
  end

  def test_matches_unix_scheme_in_any_letter_case
    stub_redirect('/hop', 'UNIX:///admin')
    stub_ok('/admin')

    response = silence_warnings { post("#{REMOTE}/hop", socket: SOCKET) }

    assert_equal 302, response.status
    assert_equal %w[/hop], paths
  end

  def test_drops_socket_when_redirect_leaves_unix_socket
    stub_redirect('/start', "#{REMOTE}/new")
    stub_ok('/new')

    assert_equal 200, post('unix:///start', socket: SOCKET).status
    assert_equal 'http', @requests.last[:scheme]
    refute @requests.last.key?(:socket)
  end

  def test_resolves_relative_location_against_request_path_on_unix_socket
    {
      'new' => ['/foo/new', nil],
      '../new' => ['/new', nil],
      '?page=2' => ['/foo/start', 'page=2']
    }.each do |location, expected|
      @requests.clear
      Excon.stubs.clear
      stub_ok(expected.first)
      # the newest stub is matched first, and only the first request has page=1
      stub_redirect('/foo/start', location, query: 'page=1')

      assert_equal 200, post('unix:///foo/start?page=1', socket: SOCKET).status, "to #{location}"
      assert_equal expected, @requests.last.values_at(:path, :query), "to #{location}"
    end
  end

  def test_follows_redirects_within_unix_socket
    ['/new', 'unix:///new'].each do |location|
      @requests.clear
      stub_redirect('/start', location)
      stub_ok('/new')

      assert_equal 200, post('unix:///start', socket: SOCKET).status, "to #{location}"
      assert_equal %w[/start /new], paths, "to #{location}"
      assert_equal ['unix', SOCKET], @requests.last.values_at(:scheme, :socket), "to #{location}"
    end
  end

  private

  def post(url, **params)
    Excon.post(
      url,
      body: 'x=1',
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      mock: true,
      **params
    )
  end

  def paths
    @requests.map { |request| request[:path] }
  end

  def stub_redirect(path, location, status = 302, **match)
    stub_response(path, { headers: { 'Location' => location }, status: status }, **match)
  end

  def stub_ok(path)
    stub_response(path, { status: 200 })
  end

  # Records the request as it was sent, since excon changes it afterwards
  def stub_response(path, response, **match)
    Excon.stub({ path: path, **match }) do |request|
      @requests << request.dup
      response
    end
  end
end

# redirecting.ru answers POST /first with a 303 to /second, and GET /second
# with 'ok' only if the request has no body, no Content-Length and no
# Transfer-Encoding (otherwise it dumps the request env as JSON). It answers
# POST /307 and /308 with that status to /echo, which returns the request body.
# GET /moved is a 302 to /second with the body 'moved'. GET /no_location and
# /to_unix are 302s that aren't followed, with the path in words as the body.
class RedirectFollowerPostTest < Minitest::Test
  include TestServer
  include WithoutProxyEnv

  test_server :webrick, 'redirecting.ru'

  def test_drops_body_and_content_length_when_303_turns_post_into_get
    response = Excon.post(
      'http://127.0.0.1:9292',
      path: '/first',
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      body: 'a=Some_content'
    )

    assert_equal 'ok', response.body
  end

  def test_drops_request_block_when_303_turns_post_into_get
    chunks = ['a=Some_content', '']
    calls = 0
    request_block = lambda do
      calls += 1
      chunks.shift
    end
    response = post_first(request_block: request_block)

    assert_equal 'ok', response.body
    # called twice for the initial POST ('a=Some_content', then ''), never for the GET
    assert_equal 2, calls
  end

  def test_drops_request_block_and_transfer_encoding_when_303_turns_post_into_get
    chunks = ['a=Some_content']
    response = post_first(
      headers: { 'Transfer-Encoding' => 'chunked' },
      request_block: -> { chunks.shift.to_s }
    )

    assert_equal 'ok', response.body
  end

  # Chunks a block can be rewound to send again
  class Chunker
    def initialize(*chunks)
      @chunks = chunks
      rewind
    end

    def call
      @remaining.shift.to_s
    end

    def rewind
      @remaining = @chunks.dup
    end
  end

  def test_sends_the_whole_request_block_again_when_method_is_kept
    [307, 308].each do |status|
      response = post_first(path: "/#{status}", request_block: Chunker.new('Some_', 'content'))

      assert_equal 200, response.status, "after a #{status}"
      assert_equal 'Some_content', response.body, "after a #{status}"
    end
  end

  def test_does_not_resend_a_request_block_without_rewind
    [307, 308].each do |status|
      chunks = ['Some_content']
      response = silence_warnings do
        post_first(path: "/#{status}", request_block: -> { chunks.shift.to_s })
      end

      assert_equal status, response.status
    end
  end

  def test_response_block_gets_only_the_body_of_the_final_response
    assert_equal [200, 'ok'], stream(:get, '/moved')
  end

  def test_response_block_gets_only_the_body_of_the_final_response_with_expects
    assert_equal [200, 'ok'], stream(:get, '/moved', expects: [200, 302])
  end

  def test_response_block_gets_only_the_final_body_when_method_is_kept
    assert_equal [200, 'Some_content'], stream(:post, '/307', request_block: Chunker.new('Some_', 'content'))
  end

  def test_response_block_gets_the_body_of_a_redirect_without_location
    assert_equal [302, 'no location'], stream(:get, '/no_location')
  end

  def test_response_block_gets_the_body_of_a_redirect_with_an_empty_location
    # the server of redirecting.ru would make an empty Location absolute
    server = TCPServer.new('127.0.0.1', 0)
    answer = Thread.new do
      socket = server.accept
      socket.readpartial(1024)
      socket.write("HTTP/1.1 302 Found\r\nLocation: \r\nContent-Length: 5\r\n\r\nempty")
      socket.close
    end

    assert_equal [302, 'empty'], stream(:get, '/', url: "http://127.0.0.1:#{server.addr[1]}")
  ensure
    answer&.kill
    server&.close
  end

  def test_response_block_gets_the_body_of_a_redirect_to_a_unix_socket
    result = silence_warnings { stream(:get, '/to_unix') }

    assert_equal [302, 'to unix'], result
  end

  def test_response_block_gets_the_body_of_a_redirect_that_cannot_be_resent
    chunks = ['Some_content']
    result = silence_warnings { stream(:post, '/307', request_block: -> { chunks.shift.to_s }) }

    assert_equal [307, 'resend'], result
  end

  def test_response_block_gets_the_body_when_response_parser_comes_later
    # RedirectFollower doesn't see the response here, so it doesn't follow it
    middlewares = [Excon::Middleware::RedirectFollower] + Excon.defaults[:middlewares]

    assert_equal [302, 'moved'], stream(:get, '/moved', middlewares: middlewares)
  end

  private

  # Returns the status and everything the :response_block was given.
  def stream(method, path, url: 'http://127.0.0.1:9292', middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower], **params)
    streamed = +''
    response = Excon.new(url, middlewares: middlewares).request(
      method: method, path: path, response_block: ->(chunk, _remaining, _total) { streamed << chunk }, **params
    )

    [response.status, streamed]
  end

  def post_first(path: '/first', **params)
    Excon.post(
      'http://127.0.0.1:9292',
      path: path,
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::RedirectFollower],
      **params
    )
  end
end
