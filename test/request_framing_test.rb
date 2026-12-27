# frozen_string_literal: true

require 'test_helper'
require 'socket'
require 'tempfile'
require 'tmpdir'
require 'fileutils'

# excon sets the framing headers (Content-Length, Transfer-Encoding) itself,
# from the body it writes, so a caller's own framing headers can't make part
# of the body read as another request.
#
# The fixture is a raw keep-alive HTTP/1.1 server that frames each request as
# RFC 9112 section 6.3 says (Transfer-Encoding before Content-Length). For each
# request it parses, it records the request line, the framing header lines, and
# the body. It answers with the request line, so a response can be matched to
# its request, and with 200 OK unless a test has queued another status in
# @responses.
class RequestFramingTest < Minitest::Test
  BODY = "DELETE /smuggled HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"

  Parsed = Struct.new(:line, :framing, :body)

  def setup
    @parsed = Queue.new
    @responses = Queue.new
    @server = TCPServer.new('127.0.0.1', 0)
    @thread = Thread.new do
      loop do
        client = @server.accept
        Thread.new(client) { |socket| serve(socket) }
      end
    end
    @url = "http://127.0.0.1:#{@server.addr[1]}"
  end

  def teardown
    @thread.kill
    @server.close
  end

  def serve(socket)
    loop do
      head = socket.gets("\r\n\r\n") or break
      line, *fields = head.chomp("\r\n\r\n").split("\r\n")
      framing = fields.grep(/\A(content-length|transfer-encoding):/i)
      body = +''
      if framing.any? { |f| f.match?(/\Atransfer-encoding:/i) }
        while (size = socket.gets("\r\n").to_i(16)).positive?
          body << socket.read(size)
          socket.read(2)
        end
        socket.read(2)
      elsif (length = framing.first)
        body << socket.read(length.split(':', 2).last.to_i)
      end
      @parsed << Parsed.new(line, framing, body)
      status = @responses.empty? ? '200 OK' : @responses.pop
      socket.write("HTTP/1.1 #{status}\r\nContent-Length: #{line.bytesize}\r\n\r\n#{line}")
    end
  rescue IOError, SystemCallError
    nil # the client closed the connection
  ensure
    socket.close
  end

  # every request the server has parsed: waits for the expected number, then
  # briefly for any more, such as one smuggled in the body of another
  def parsed(expected = 1)
    requests = Array.new(expected) { @parsed.pop(timeout: 5) }.compact
    sleep 0.1
    requests << @parsed.pop until @parsed.empty?
    requests
  end

  def sizeless_body(content = BODY)
    body = Object.new
    body.define_singleton_method(:read) { |_length = nil| (@chunks ||= [content]).shift }
    body.define_singleton_method(:rewind) { @chunks = nil }
    body
  end

  def closed_pipe(content)
    reader, writer = IO.pipe
    writer.write(content)
    writer.close
    reader
  end

  def test_caller_content_length_shorter_than_body_is_replaced
    Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '0' }, body: BODY)

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
    assert_equal BODY, requests.first.body
  end

  def test_caller_content_length_in_lower_case_is_replaced
    Excon.post(@url, path: '/hook', headers: { 'content-length' => '0' }, body: BODY)

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
  end

  # excon can't send the body as given under a caller Transfer-Encoding, so it
  # refuses the header rather than send a pre-chunked body under Content-Length
  def test_caller_transfer_encoding_raises
    error = assert_raises(Excon::Error::InvalidHeaderValue) do
      Excon.post(@url, path: '/hook', headers: { 'transfer-encoding' => 'chunked' }, body: "0\r\n\r\n#{BODY}")
    end
    assert_includes error.message, ':request_block'
    assert_empty parsed(0)
  end

  def test_caller_transfer_encoding_without_body_raises
    assert_raises(Excon::Error::InvalidHeaderValue) do
      Excon.get(@url, path: '/get', headers: { 'Transfer-Encoding' => 'gzip' })
    end
  end

  def test_request_block_accepts_caller_transfer_encoding_chunked
    chunks = [BODY, '']
    Excon.post(@url, path: '/hook', headers: { 'transfer-encoding' => 'Chunked' }, request_block: -> { chunks.shift })

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ['Transfer-Encoding: chunked'], requests.first.framing
    assert_equal BODY, requests.first.body
  end

  def test_request_block_with_other_caller_transfer_encoding_raises
    chunks = [BODY, '']
    assert_raises(Excon::Error::InvalidHeaderValue) do
      Excon.post(@url, path: '/hook', headers: { 'Transfer-Encoding' => 'gzip, chunked' }, request_block: -> { chunks.shift })
    end
    assert_empty parsed(0)
  end

  def test_request_block_rejects_an_unsupported_coding_before_another_spelling
    headers = { 'transfer-encoding' => 'gzip', 'Transfer-Encoding' => 'chunked' }
    assert_raises(Excon::Error::InvalidHeaderValue) do
      Excon.post(@url, headers: headers, request_block: -> { '' })
    end
    assert_empty parsed(0)
  end

  def test_middleware_can_replace_headers_with_a_plain_hash
    middleware = Class.new(Excon::Middleware::Base) do
      def request_call(datum)
        datum[:headers] = { 'content-length' => '0' }
        super
      end
    end
    Excon.post(@url, middlewares: Excon.defaults[:middlewares] + [middleware], body: 'hello')

    assert_equal ['Content-Length: 5'], parsed.first.framing
  end

  def test_replaced_connection_headers_with_conflicting_content_lengths_raise
    connection = Excon.new(@url)
    connection.data[:headers] = { 'Content-Length' => '5', 'content-length' => '3' }
    reader = closed_pipe('hello')

    assert_raises(Excon::Error::InvalidHeaderValue) do
      connection.post(path: '/hook', body: reader)
    end
    assert_empty parsed(0)
  ensure
    reader&.close
    connection&.reset
  end

  def test_request_block_drops_caller_content_length
    chunks = [BODY, '']
    Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '0' }, request_block: -> { chunks.shift })

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ['Transfer-Encoding: chunked'], requests.first.framing
    assert_equal BODY, requests.first.body
  end

  def test_persistent_connection_next_request_gets_its_own_response
    connection = Excon.new(@url, persistent: true)
    connection.post(path: '/hook', headers: { 'Content-Length' => '0' }, body: BODY)
    response = connection.get(path: '/next')

    assert_equal 'GET /next HTTP/1.1', response.body
  ensure
    connection&.reset
  end

  def test_get_without_body_drops_caller_content_length
    Excon.get(@url, path: '/get', headers: { 'Content-Length' => '5' })

    requests = parsed
    assert_equal ['GET /get HTTP/1.1'], requests.map(&:line)
    assert_empty requests.first.framing
  end

  def test_head_without_body_sends_no_content_length
    Excon.head(@url, path: '/none')

    requests = parsed
    assert_equal ['HEAD /none HTTP/1.1'], requests.map(&:line)
    assert_empty requests.first.framing
  end

  def test_options_without_body_sends_no_content_length
    Excon.options(@url, path: '/none')

    requests = parsed
    assert_equal ['OPTIONS /none HTTP/1.1'], requests.map(&:line)
    assert_empty requests.first.framing
  end

  def test_options_without_body_drops_caller_content_length
    Excon.options(@url, path: '/none', headers: { 'Content-Length' => '5' })

    requests = parsed
    assert_equal ['OPTIONS /none HTTP/1.1'], requests.map(&:line)
    assert_empty requests.first.framing
  end

  def test_head_with_body_sends_content_length
    Excon.head(@url, path: '/hook', body: BODY)

    requests = parsed
    assert_equal ['HEAD /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
    assert_equal BODY, requests.first.body
  end

  def test_options_with_body_sends_content_length
    Excon.options(@url, path: '/hook', body: BODY)

    requests = parsed
    assert_equal ['OPTIONS /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
    assert_equal BODY, requests.first.body
  end

  def test_delete_without_body_sends_content_length_zero
    Excon.delete(@url, path: '/none')

    requests = parsed
    assert_equal ['DELETE /none HTTP/1.1'], requests.map(&:line)
    assert_equal ['Content-Length: 0'], requests.first.framing
  end

  def test_multibyte_string_body_uses_byte_length
    body = 'ünïcödé'
    Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '1' }, body: body)

    requests = parsed
    assert_equal ["Content-Length: #{body.bytesize}"], requests.first.framing
    assert_equal body.b, requests.first.body.b
  end

  def test_file_body_in_several_chunks_uses_file_size
    file = Tempfile.new('framing')
    file.write('x' * 100_000)
    file.flush
    Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '0' }, body: file, chunk_size: 4096)

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ['Content-Length: 100000'], requests.first.framing
    assert_equal 'x' * 100_000, requests.first.body
  ensure
    file&.close!
  end

  def test_body_without_size_or_content_length_sends_no_body_bytes
    Excon.post(@url, path: '/hook', body: sizeless_body)

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ['Content-Length: 0'], requests.first.framing
    assert_equal '', requests.first.body
  end

  # a pipe's stat.size is 0 whatever it holds, so its caller Content-Length is kept
  def test_pipe_body_uses_caller_content_length
    reader, writer = IO.pipe
    writer.write(BODY)
    writer.close
    Excon.post(@url, path: '/hook', headers: { 'content-length' => BODY.bytesize.to_s }, body: reader)

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
    assert_equal BODY, requests.first.body
  ensure
    reader&.close
  end

  def test_pipe_body_without_content_length_sends_no_body_bytes
    reader, writer = IO.pipe
    writer.write(BODY)
    writer.close
    Excon.post(@url, path: '/hook', body: reader)

    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ['Content-Length: 0'], requests.first.framing
    assert_equal '', requests.first.body
  ensure
    reader&.close
  end

  # a FIFO opened as a File reports size 0 too
  def test_fifo_body_uses_caller_content_length
    skip 'needs File.mkfifo' unless File.respond_to?(:mkfifo)

    dir = Dir.mktmpdir
    path = File.join(dir, 'fifo')
    File.mkfifo(path)
    writer = Thread.new { File.write(path, BODY) }
    File.open(path) do |fifo|
      Excon.post(@url, path: '/hook', headers: { 'Content-Length' => BODY.bytesize.to_s }, body: fifo)
    end
    writer.join

    requests = parsed
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
    assert_equal BODY, requests.first.body
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  def test_body_longer_than_caller_content_length_is_cut_off
    reader, writer = IO.pipe
    writer.write(BODY)
    writer.close
    Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '5' }, body: reader)

    # only the declared bytes were sent, so the rest is not read as another request
    requests = parsed
    assert_equal ['POST /hook HTTP/1.1'], requests.map(&:line)
    assert_equal ['Content-Length: 5'], requests.first.framing
    assert_equal BODY[0, 5], requests.first.body
  ensure
    reader&.close
  end

  def test_body_shorter_than_caller_content_length_raises
    reader, writer = IO.pipe
    writer.write('short')
    writer.close
    assert_raises(Excon::Error::InvalidBody) do
      Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '50' }, body: reader)
    end
  ensure
    reader&.close
  end

  def test_body_shorter_than_caller_content_length_resets_persistent_connection
    connection = Excon.new(@url, persistent: true)
    reader, writer = IO.pipe
    writer.write('short')
    writer.close
    assert_raises(Excon::Error::InvalidBody) do
      connection.post(path: '/hook', headers: { 'Content-Length' => '50' }, body: reader)
    end

    # the next request opens a new connection rather than being read as the rest of the body
    assert_equal 'GET /next HTTP/1.1', connection.get(path: '/next').body
  ensure
    reader&.close
    connection&.reset
  end

  def test_invalid_caller_content_length_for_body_without_size_raises
    reader, writer = IO.pipe
    writer.close
    error = assert_raises(Excon::Error::InvalidHeaderValue) do
      Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '5, 50' }, body: reader)
    end
    assert_includes error.message, '"5, 50"'
    assert_empty parsed(0)
  ensure
    reader&.close
  end

  def test_conflicting_caller_content_lengths_for_body_without_size_raise
    reader, writer = IO.pipe
    writer.close
    assert_raises(Excon::Error::InvalidHeaderValue) do
      Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '5', 'content-length' => '50' }, body: reader)
    end
  ensure
    reader&.close
  end

  def test_conflicting_caller_content_lengths_in_one_array_value_raise
    reader, writer = IO.pipe
    writer.close
    assert_raises(Excon::Error::InvalidHeaderValue) do
      Excon.post(@url, path: '/hook', headers: { 'Content-Length' => %w[5 50] }, body: reader)
    end
  ensure
    reader&.close
  end

  # Content-Length is 1*DIGIT, so a sign or Ruby's Integer() extras such as "1_0" are refused
  def test_non_digit_caller_content_length_for_body_without_size_raises
    %w[-1 1_0 +5 0x5].each do |length|
      reader, writer = IO.pipe
      writer.close
      assert_raises(Excon::Error::InvalidHeaderValue, length) do
        Excon.post(@url, path: '/hook', headers: { 'Content-Length' => length }, body: reader)
      end
    ensure
      reader&.close
    end
  end

  def test_caller_content_length_with_surrounding_whitespace_is_accepted
    reader, writer = IO.pipe
    writer.write(BODY)
    writer.close
    Excon.post(@url, path: '/hook', headers: { 'Content-Length' => " #{BODY.bytesize} " }, body: reader)

    requests = parsed
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
    assert_equal BODY, requests.first.body
  ensure
    reader&.close
  end

  def test_request_block_accepts_caller_transfer_encoding_chunked_in_an_array
    chunks = [BODY, '']
    Excon.post(@url, path: '/hook', headers: { 'Transfer-Encoding' => ['chunked'] }, request_block: -> { chunks.shift })

    requests = parsed
    assert_equal ['Transfer-Encoding: chunked'], requests.first.framing
    assert_equal BODY, requests.first.body
  end

  # a body whose #read ignores its length could otherwise write past Content-Length
  def test_body_read_returning_more_than_asked_raises_before_writing_it
    body = sizeless_body("hello\r\n\r\n#{BODY}")
    def body.size = 5
    assert_raises(Excon::Error::InvalidBody) do
      Excon.post(@url, path: '/hook', body: body)
    end

    # the first read comes before the headers are written, so nothing was sent
    assert_empty parsed(0)
  end

  def test_headers_longer_than_chunk_size_still_send_whole_body
    Excon.post(@url, path: '/hook', body: BODY, chunk_size: 8)

    requests = parsed
    assert_equal ["Content-Length: #{BODY.bytesize}"], requests.first.framing
    assert_equal BODY, requests.first.body
  end

  def test_empty_file_body_sends_content_length_zero
    file = Tempfile.new('framing')
    Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '5' }, body: file)

    requests = parsed
    assert_equal ['Content-Length: 0'], requests.first.framing
    assert_equal '', requests.first.body
  ensure
    file&.close!
  end

  def test_idempotent_retry_of_sized_body_replaces_caller_content_length_again
    @responses << '500 Internal Server Error'
    response = Excon.post(@url, path: '/hook', headers: { 'Content-Length' => '0' }, body: BODY, expects: [200],
                                idempotent: true, retry_limit: 2, retry_errors: [Excon::Error::HTTPStatus])

    assert_equal 200, response.status
    requests = parsed(2)
    assert_equal [["Content-Length: #{BODY.bytesize}"]] * 2, requests.map(&:framing)
  end
end
