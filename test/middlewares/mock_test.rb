# frozen_string_literal: true

require_relative '../test_helper'

# With mock: true, the Mock middleware (a default) answers a request from the
# first stub (newest first) whose request params all match, without touching
# the network, so none of these hosts need to exist. A stub's response is
# either a hash or a block called with the request params. A request with no
# matching stub raises StubNotFound, unless allow_unstubbed_requests is set.
module MockTestHelpers
  def teardown
    Excon.stubs.clear
    super
  end

  private

  def connection
    Excon.new('http://127.0.0.1:9292', mock: true)
  end

  # Returns the chunks a request yields to a :response_block.
  def collect_chunks(**request_params)
    chunks = []
    connection.request(**request_params, response_block: ->(chunk, _remaining, _total) { chunks << chunk })
    chunks
  end

  def request_with_empty_response_block(**request_params)
    connection.request(**request_params, response_block: ->(_, _, _) {})
  end

  # Answers any request and returns the headers its params carried.
  def request_headers_sent
    headers = nil
    Excon.stub({}) do |params|
      headers = params[:headers]
      {}
    end
    yield
    headers
  end
end

class MockStubTest < Minitest::Test
  include WithoutProxyEnv
  include MockTestHelpers

  def test_stub_without_response_raises
    assert_raises(ArgumentError) { Excon.stub({}) }
  end

  def test_stub_with_both_response_and_block_raises
    assert_raises(ArgumentError) { Excon.stub({}, {}) { nil } }
  end

  def test_request_without_stub_raises
    assert_raises(Excon::Errors::StubNotFound) do
      connection.request(method: :get, path: '/content-length/100')
    end
  end

  def test_request_without_stub_redacts_authorization_in_any_letter_case
    error = assert_raises(Excon::Errors::StubNotFound) do
      connection.request(method: :get, headers: { 'authorization' => 'Bearer secret' })
    end
    refute_includes error.message, 'secret'
  end

  def test_stub_matches_a_header_name_in_any_letter_case
    Excon.stub({ headers: { 'X-Test' => 'yes' } }, { status: 200 })

    response = connection.request(method: :get, path: '/', headers: { 'x-test' => 'yes' })

    assert_equal 200, response.status
  end

  def test_middleware_reads_a_stubbed_header_in_any_letter_case
    content_type = nil
    reader = Class.new(Excon::Middleware::Base) do
      define_method :response_call do |datum|
        content_type = datum[:response][:headers]['content-type']
        super(datum)
      end
    end
    Excon.stub({}, { headers: { 'Content-Type' => 'text/plain' } })

    connection.request(method: :get, middlewares: [reader] + Excon.defaults[:middlewares])

    assert_equal 'text/plain', content_type
  end

  def test_request_not_matching_stub_raises
    Excon.stub({ method: :post }, { body: 'body' })

    assert_raises(Excon::Errors::StubNotFound) do
      Excon.get('http://127.0.0.1:9292/', mock: true)
    end
  end

  def test_request_without_query_does_not_match_regexp_query
    Excon.stub({ query: /page=\d+/ }, {})

    assert_raises(Excon::Errors::StubNotFound) { connection.request(method: :get) }
  end

  def test_request_without_query_matches_regexp_query_that_allows_an_empty_one
    Excon.stub({ query: /\A(page=\d+)?\z/ }, { body: 'body' })

    assert_equal 'body', connection.request(method: :get).body
    assert_equal 'body', connection.request(method: :get, query: { page: 2 }).body
    assert_raises(Excon::Errors::StubNotFound) { connection.request(method: :get, query: 'a=1') }
  end

  def test_stub_returns_response_params
    Excon.stub({ method: :get }, { body: 'body', status: 200 })

    response = connection.request(method: :get, path: '/content-length/100')

    assert_equal 'body', response.body
    assert_equal({}, response.headers)
    assert_equal 200, response.status
  end

  def test_stub_yields_body_to_response_block
    Excon.stub({ method: :get }, { body: 'body', status: 200 })

    assert_equal ['body'], collect_chunks(method: :get, path: '/content-length/100')
  end

  def test_stub_body_is_empty_with_response_block
    Excon.stub({ method: :get }, { body: 'body', status: 200 })

    response = request_with_empty_response_block(method: :get, path: '/content-length/100')

    assert_equal '', response.body
  end

  def test_stub_matches_file_body_against_its_contents
    file_path = data_path('xs')
    Excon.stub({ body: File.read(file_path), method: :get }, { status: 200 })

    response = File.open(file_path) do |file|
      connection.request(body: file, method: :get, path: '/')
    end

    assert_equal 200, response.status
  end

  def test_request_with_non_string_body_raises
    Excon.stub({ body: 42, method: :get }, { status: 200 })

    assert_raises(Excon::Errors::InvalidStub) do
      connection.request(body: 42, method: :get, path: '/')
    end
  end

  def test_long_body_is_yielded_in_chunks
    Excon.stub({}, { body: 'x' * (Excon::DEFAULT_CHUNK_SIZE + 1) })

    chunks = collect_chunks(method: :get, path: '/content-length/100')

    assert_equal 2, chunks.length
    assert_equal 'x' * Excon::DEFAULT_CHUNK_SIZE, chunks[0]
    assert_equal 'x', chunks[1]
  end

  def test_multibyte_body_is_yielded_in_chunks_of_chunk_size_bytes
    Excon.stub({}, { body: 'ééé' })

    chunks = collect_chunks(chunk_size: 2, method: :get, path: '/')

    assert_equal ['é'.b, 'é'.b, 'é'.b], chunks
  end

  def test_long_body_is_empty_with_response_block
    Excon.stub({}, { body: 'x' * (Excon::DEFAULT_CHUNK_SIZE + 1) })

    response = request_with_empty_response_block(method: :get, path: '/content-length/100')

    assert_equal '', response.body
  end

  def test_unexpected_status_raises_with_response
    Excon.stub({}, { status: 404, body: 'Not Found' })

    error = assert_raises(Excon::Errors::NotFound) do
      connection.request(expects: 200, method: :get, path: '/')
    end

    assert_instance_of Excon::Response, error.response
  end

  def test_unexpected_status_does_not_call_response_block
    Excon.stub({}, { status: 404, body: 'Not Found' })

    assert_raises(Excon::Errors::NotFound) do
      connection.request(
        expects: 200, method: :get, path: '/', response_block: proc { flunk 'response_block was called' }
      )
    end
  end
end

# A stub's :url is split into host, path, port, query and scheme (and an
# Authorization header for any userinfo), each matched separately.
class MockStubUrlTest < Minitest::Test
  include WithoutProxyEnv
  include MockTestHelpers

  def test_url_without_trailing_slash_matches_request_without_it
    Excon.stub({ url: 'http://example.com' }, { body: 'body', status: 200 })

    response = Excon.get('http://example.com', mock: true)

    assert_equal 200, response.status
    assert_equal 'body', response.body
  end

  def test_url_without_trailing_slash_matches_request_with_it
    Excon.stub({ url: 'http://example.com' }, { body: 'body', status: 200 })

    response = Excon.get('http://example.com/', mock: true)

    assert_equal 200, response.status
    assert_equal 'body', response.body
  end

  def test_url_query_matches_query_in_url
    Excon.stub({ url: 'http://example.com?foo=bar' }, { body: 'body', status: 200 })

    response = Excon.get('http://example.com?foo=bar', mock: true)

    assert_equal 200, response.status
    assert_equal 'body', response.body
  end

  def test_url_query_matches_query_hash
    Excon.stub({ url: 'http://example.com?foo=bar' }, { body: 'body', status: 200 })

    response = Excon.get('http://example.com', query: { 'foo' => 'bar' }, mock: true)

    assert_equal 200, response.status
    assert_equal 'body', response.body
  end

  def test_url_escaped_query_matches_query_in_url
    Excon.stub({ url: 'http://example.com?a=b+c' }, { body: 'body', status: 200 })

    response = Excon.get('http://example.com?a=b+c', mock: true)

    assert_equal 200, response.status
    assert_equal 'body', response.body
  end

  def test_url_escaped_query_matches_query_hash
    # the hash value is escaped, so 'b c' becomes 'b+c'
    Excon.stub({ url: 'http://example.com?a=b+c' }, { body: 'body', status: 200 })

    response = Excon.get('http://example.com', query: { 'a' => 'b c' }, mock: true)

    assert_equal 200, response.status
    assert_equal 'body', response.body
  end

  def test_url_with_userinfo_matches
    Excon.stub({ url: 'https://user:pass@foo.bar.com:9999/baz?quux=true' }, { status: 200 })

    response = Excon.new('https://user:pass@foo.bar.com:9999/baz?quux=true', mock: true).get(expects: 200)

    assert_equal 200, response.status
  end

  def test_url_userinfo_keeps_caller_authorization_in_any_letter_case
    stub = Excon.stub({ url: 'http://user:pass@example.com/', headers: { 'authorization' => 'Bearer token' } },
                      { status: 200 })

    # the stub matches only the caller's header, not a Basic one as well
    assert_equal({ 'authorization' => 'Bearer token' }, stub.first[:headers])
  end
end

# A block stub is called with the request params, plus any Regexp matches in
# params[:captures], and returns the response params.
class MockBlockStubTest < Minitest::Test
  include WithoutProxyEnv
  include MockTestHelpers

  # the headers excon sends by default
  REQUEST_HEADERS = {
    'Accept' => '*/*',
    'Accept-Encoding' => 'deflate, gzip',
    'Host' => '127.0.0.1:9292',
    'User-Agent' => "excon/#{Excon::VERSION}"
  }.freeze

  def stub_echo
    Excon.stub({ body: 'body', method: :get }) do |params|
      { body: params[:body], headers: params[:headers], status: 200 }
    end
  end

  def test_block_receives_regexp_captures
    Excon.stub({ path: %r{/tests/(\S+)} }) do |params|
      { body: params[:captures][:path].first, status: 200 }
    end

    response = connection.request(method: :get, path: '/tests/test')

    assert_equal 'test', response.body
    assert_equal({}, response.headers)
    assert_equal 200, response.status
  end

  def test_block_receives_a_symbol_host_first
    Excon.stub({}) do |params|
      headers = params[:headers]
      assert_kind_of Hash, headers
      assert_equal :Host, headers.keys.first
      assert_equal 'example.org', headers['host']
      {}
    end
    connection.get(headers: { Host: 'example.org' }.freeze)
  end

  def test_request_overrides_defaults_and_keeps_one_spelling
    Excon.stub({}) do |params|
      headers = params[:headers]
      assert_equal 'last', headers['X-NAME']
      assert_equal({ 'Host' => 'foo.com', 'x-name' => 'last', 'Accept-Encoding' => 'deflate, gzip' }, headers)
      {}
    end
    client = Excon.new('http://foo.com/', mock: true, headers: { 'X-NAME' => 'default' })
    client.get(headers: { 'x-name' => 'first', 'X-Name' => 'last' }.freeze)
    assert_equal 'default', client.data[:headers]['X-NAME']
  end

  def test_connection_header_edits_after_initialize_are_sent_without_a_proxy
    headers = { 'Authorization' => 'old' }
    client = Excon.new('http://foo.com/', mock: true, headers: headers)
    headers['Authorization'] = 'new'

    sent = request_headers_sent { client.get }

    assert_equal 'new', sent['Authorization']
  end

  def test_connection_headers_added_after_initialize_are_sent_without_a_proxy
    headers = {}
    client = Excon.new('http://foo.com/', mock: true, headers: headers)
    headers['X-Token'] = 'new'

    sent = request_headers_sent { client.get }

    assert_equal 'new', sent['X-Token']
  end

  def test_connection_header_edits_after_initialize_are_not_sent_behind_an_http_proxy
    headers = { 'Authorization' => 'old' }
    client = Excon.new('http://foo.com/', proxy: 'http://proxy.com', mock: true, headers: headers)
    headers['Authorization'] = 'new'

    sent = request_headers_sent { client.get }

    assert_equal 'old', sent['Authorization']
  end

  def test_connection_headers_added_after_initialize_are_not_sent_behind_an_http_proxy
    headers = {}
    client = Excon.new('http://foo.com/', proxy: 'http://proxy.com', mock: true, headers: headers)
    headers['X-Token'] = 'new'

    sent = request_headers_sent { client.get }

    assert_nil sent['X-Token']
  end

  def test_replaced_connection_headers_keep_a_host_spelling
    client = Excon.new('http://foo.com/', mock: true)
    client.data[:headers] = { 'host' => 'example.org' }

    sent = request_headers_sent { client.get }

    assert_equal 'host', sent.keys.first
    assert_equal 'example.org', sent['host']
    refute_includes sent.keys, 'Host'
  end

  def test_block_receives_regexp_captures_from_query
    Excon.stub({ query: /page=(\d+)/ }) { |params| { body: params[:captures][:query].first } }

    assert_equal '2', connection.request(method: :get, query: { page: 2 }).body
    assert_equal '3', connection.request(method: :get, query: 'page=3').body
  end

  def test_block_receives_request_params
    stub_echo

    response = connection.request(body: 'body', method: :get, path: '/content-length/100')

    assert_equal 'body', response.body
    assert_equal REQUEST_HEADERS, response.headers
    assert_equal 200, response.status
  end

  def test_block_response_body_is_yielded_to_response_block
    stub_echo

    assert_equal ['body'], collect_chunks(body: 'body', method: :get, path: '/content-length/100')
  end

  def test_block_response_body_is_empty_with_response_block
    stub_echo

    response = request_with_empty_response_block(body: 'body', method: :get, path: '/content-length/100')

    assert_equal '', response.body
  end
end

class MockStubRegistryTest < Minitest::Test
  include WithoutProxyEnv
  include MockTestHelpers

  def test_stub_for_returns_matching_stub
    Excon.stub({}, {})

    assert_equal [{}, {}], Excon.stub_for({})
  end

  def test_unstub_returns_removed_stub
    Excon.stub({}, {})

    assert_equal [{}, {}], Excon.unstub({})
    assert_raises(Excon::Errors::StubNotFound) { connection.request(method: :get) }
  end

  def test_unstub_matches_regexp_param_by_equality
    request_params = { path: %r{/path} }
    Excon.stub(request_params, {})

    assert_equal [{ path: %r{/path} }, {}], Excon.unstub(request_params)
  end

  def test_unstub_matches_regexp_query_by_equality
    Excon.stub({ query: /a=1/ }, {})

    assert_nil Excon.unstub({ query: /b=2/ })
    assert_equal [{ query: /a=1/ }, {}], Excon.unstub({ query: /a=1/ })
  end

  # stub_for adds :captures to the params it's given; Excon.stub keeps a copy,
  # so that doesn't add a :captures key the stub would then have to match

  def test_stub_for_with_stubbed_params_leaves_stub_matching
    request_params = { path: '/x' }
    Excon.stub(request_params, { body: 'x' })
    Excon.stub_for(request_params)

    assert_equal 'x', Excon.get('http://127.0.0.1:9292/x', mock: true).body
  end

  def test_unstub_removing_newer_stub_leaves_older_stub_matching
    request_params = { path: '/x' }
    Excon.stub(request_params, { body: 'x' })
    Excon.stub({}, { body: 'any' })

    assert_equal [{}, { body: 'any' }], Excon.unstub(request_params)
    assert_equal 'x', Excon.get('http://127.0.0.1:9292/x', mock: true).body
  end

  def test_stub_leaves_callers_params_unchanged
    request_params = { method: 'GET', path: '/x' }
    Excon.stub(request_params, {})

    assert_equal({ method: 'GET', path: '/x' }, request_params)
  end

  def test_unstub_matches_a_header_name_in_any_letter_case
    stub = Excon.stub({ headers: { 'X-Test' => 'yes' } }, {})

    assert_same stub, Excon.unstub({ headers: { 'x-test' => 'yes' } })
    assert_empty Excon.stubs
  end

  def test_unstub_without_headers_skips_a_stub_that_matches_a_header
    stub = Excon.stub({ path: '/x' }, {})
    Excon.stub({ path: '/x', headers: { 'X-Test' => 'yes' } }, {})
    Excon.stub({ path: '/x', headers: { 'X-Test' => /yes/ } }, {})

    assert_same stub, Excon.unstub({ path: '/x' })
    assert_equal 2, Excon.stubs.size
  end

  def test_unstub_without_matching_stub_returns_nil
    assert_nil Excon.unstub({})
  end

  def test_global_stubs_are_shared_across_threads
    Excon.stub({}, { body: '1' })

    # both threads see the newest stub, added by the other thread
    assert_equal '2', stub_and_request_on_another_thread('2')
    assert_equal '2', connection.request(method: :get).body
  end

  def test_local_stubs_are_per_thread
    with_local_stubs do
      Excon.stub({}, { body: '1' })

      assert_equal '2', stub_and_request_on_another_thread('2')
      # the other thread's stub isn't visible here
      assert_equal '1', connection.request(method: :get).body
    end
  end

  private

  def stub_and_request_on_another_thread(body)
    Thread.new do
      Excon.stub({}, { body: body })
      connection.request(method: :get).body
    end.value
  end

  def with_local_stubs
    original_defaults = Excon.defaults
    Excon.defaults = Excon.defaults.merge(stubs: :local)
    yield
  ensure
    Excon.stubs.clear
    Excon.defaults = original_defaults
  end
end

# The Mock middleware counts each request a stub answers, keyed by the stub
# object Excon.stub returns (so two identical stubs are counted apart).
# Excon.stub_call_count reads a count; Excon.verify_stubs raises StubNotCalled
# if any stub (or any of the stubs passed to it) has a count of zero.
class MockStubCallCountTest < Minitest::Test
  include WithoutProxyEnv
  include MockTestHelpers

  def test_stub_call_count_is_zero_before_any_request
    stub = Excon.stub({}, {})

    assert_equal 0, Excon.stub_call_count(stub)
  end

  def test_stub_call_count_counts_each_matched_request
    stub = Excon.stub({}, {})
    2.times { connection.request(method: :get) }

    assert_equal 2, Excon.stub_call_count(stub)
  end

  def test_stub_call_count_ignores_requests_matching_another_stub
    get_stub = Excon.stub({ method: :get }, {})
    Excon.stub({ method: :post }, {})
    connection.request(method: :post)

    assert_equal 0, Excon.stub_call_count(get_stub)
  end

  def test_stub_for_does_not_count_as_call
    stub = Excon.stub({}, {})
    Excon.stub_for({})

    assert_equal 0, Excon.stub_call_count(stub)
  end

  def test_stub_for_returns_stub_with_its_count
    Excon.stub({}, {})
    connection.request(method: :get)

    assert_equal 1, Excon.stub_call_count(Excon.stub_for({}))
  end

  def test_block_stub_that_raises_still_counts
    stub = Excon.stub({}) { raise ArgumentError, 'from stub' }

    assert_raises(ArgumentError) { connection.request(method: :get) }
    assert_equal 1, Excon.stub_call_count(stub)
  end

  def test_older_identical_stub_is_not_counted
    older = Excon.stub({ path: '/x' }, {})
    newer = Excon.stub({ path: '/x' }, {})
    connection.request(method: :get, path: '/x')

    # the newest matching stub answers; equal stubs are still counted apart
    assert_equal 1, Excon.stub_call_count(newer)
    assert_equal 0, Excon.stub_call_count(older)
  end

  def test_stub_added_directly_to_stubs_is_counted
    stub = [{}, {}]
    Excon.stubs.unshift(stub)
    connection.request(method: :get)

    assert_equal 1, Excon.stub_call_count(stub)
  end

  def test_cleared_stub_count_is_dropped_when_next_stub_is_added
    stub = Excon.stub({}, {})
    connection.request(method: :get)
    Excon.stubs.clear
    Excon.stub({}, {})

    assert_equal 0, Excon.stub_call_count(stub)
  end

  def test_local_stub_call_counts_are_per_thread
    with_local_stubs do
      stub = Excon.stub({}, {})
      connection.request(method: :get)

      # another thread has its own counts, which don't include this stub
      assert_equal 0, Thread.new { Excon.stub_call_count(stub) }.value
      assert_equal 1, Excon.stub_call_count(stub)
    end
  end

  def test_verify_stubs_returns_true_when_all_stubs_called
    Excon.stub({ method: :get }, {})
    Excon.stub({ method: :post }, {})
    connection.request(method: :get)
    connection.request(method: :post)

    assert Excon.verify_stubs
  end

  def test_verify_stubs_returns_true_without_stubs
    assert Excon.verify_stubs
  end

  def test_verify_stubs_raises_when_a_stub_was_not_called
    Excon.stub({ method: :get }, {})
    Excon.stub({ method: :post, path: '/never' }, {})
    connection.request(method: :get)

    error = assert_raises(Excon::Error::StubNotCalled) { Excon.verify_stubs }
    assert_match(/1 of 2 stubs not called/, error.message)
    assert_match(%r{"/never"}, error.message)
    refute_match(/:get/, error.message)
  end

  def test_verify_stubs_raises_legacy_errors_class
    Excon.stub({}, {})

    assert_raises(Excon::Errors::StubNotCalled) { Excon.verify_stubs }
  end

  def test_verify_stubs_with_stubs_checks_only_those
    Excon.stub({}, { body: 'fallback' })
    stub = Excon.stub({ path: '/x' }, {})
    connection.request(method: :get, path: '/x')

    # the uncalled catch-all stub isn't checked
    assert Excon.verify_stubs(stub)
  end

  def test_verify_stubs_with_stubs_raises_for_uncalled_one
    called = Excon.stub({ path: '/x' }, {})
    uncalled = Excon.stub({ path: '/y' }, {})
    connection.request(method: :get, path: '/x')

    assert_raises(Excon::Error::StubNotCalled) { Excon.verify_stubs(called, uncalled) }
  end

  private

  def with_local_stubs
    original_defaults = Excon.defaults
    Excon.defaults = Excon.defaults.merge(stubs: :local)
    yield
  ensure
    Excon.stubs.clear
    Excon.defaults = original_defaults
  end
end

# allow_unstubbed_requests sends a request that matches no stub to the server.
class MockUnstubbedRequestTest < Minitest::Test
  include TestServer
  include WithoutProxyEnv
  include MockTestHelpers

  test_server :exec, 'good_ipv4.rb'

  def test_allow_unstubbed_requests_sends_request
    Excon.stub({ path: '/echo/request_count' }, { body: 'body' })

    response = Excon.get('http://127.0.0.1:9292/echo/request', mock: true, allow_unstubbed_requests: true)

    assert_equal 200, response.status
    refute_equal 'body', response.body
  end
end
