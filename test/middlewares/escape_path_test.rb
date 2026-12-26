# frozen_string_literal: true

require_relative '../test_helper'

# basic.ru answers GET '/echo dirty' (once unescaped) with 200 and anything
# else it doesn't know with 404, so a 200 means the path reached the server
# escaped exactly once.
class EscapePathTest < Minitest::Test
  include TestServer

  test_server :webrick, 'basic.ru'

  def connection
    Excon::Connection.new(
      host: '127.0.0.1',
      hostname: '127.0.0.1',
      middlewares: Excon.defaults[:middlewares] + [Excon::Middleware::EscapePath],
      nonblock: false,
      port: 9292,
      scheme: 'http',
      ssl_verify_peer: false
    )
  end

  def test_leaves_encoded_path_as_is
    # escaping it again would send /echo%2520dirty, which 404s
    response = connection.request(method: :get, path: '/echo%20dirty')

    assert_equal 200, response.status
  end

  def test_encodes_unencoded_path
    response = connection.request(method: :get, path: '/echo dirty')

    assert_equal 200, response.status
  end
end

class EscapePathMockTest < Minitest::Test
  def teardown
    Excon.unstub(host: 'example.com')
  end

  # the path after EscapePath has run
  def escaped_path(path)
    middlewares = [Excon::Middleware::EscapePath] + Excon.defaults[:middlewares]
    Excon.stub({ host: 'example.com' }) { |request| { body: request.fetch(:path) } }
    Excon.new('http://example.com', mock: true, middlewares: middlewares).get(path: path).body
  end

  def test_preserves_percent_encoded_slash_in_path_segment
    assert_equal '/objects/folder%2Ffile.txt', escaped_path('/objects/folder%2Ffile.txt')
  end

  def test_encodes_percent_that_does_not_start_an_escape
    assert_equal '/100%25/a%25zz', escaped_path('/100%/a%zz')
  end

  def test_encodes_raw_characters_next_to_existing_escapes
    assert_equal '/my%20folder%2Ffile.txt', escaped_path('/my folder%2Ffile.txt')
  end
end
