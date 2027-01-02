# frozen_string_literal: true
module Excon
  class Response

    attr_accessor :data

    # backwards compatibility reader/writers
    def body=(new_body)
      @data[:body] = new_body
    end
    def body
      @data[:body]
    end
    def headers=(new_headers)
      @data[:headers] = new_headers
    end
    def headers
      @data[:headers]
    end
    def host
      @data[:host]
    end
    def scheme
      @data[:scheme]
    end
    def local_address
      @data[:local_address]
    end
    def local_port
      @data[:local_port]
    end
    def http_method # can't be named "method"
      @data[:method]
    end
    def path
      @data[:path]
    end
    def query
      @data[:query]
    end
    def port
      @data[:port]
    end
    def reason_phrase=(new_reason_phrase)
      @data[:reason_phrase] = new_reason_phrase
    end
    def reason_phrase
      @data[:reason_phrase]
    end
    def remote_ip=(new_remote_ip)
      @data[:remote_ip] = new_remote_ip
    end
    def remote_ip
      @data[:remote_ip]
    end
    def status=(new_status)
      @data[:status] = new_status
    end
    def status
      @data[:status]
    end
    def status_line
      @data[:status_line]
    end
    def status_line=(new_status_line)
      @data[:status_line] = new_status_line
    end

    def self.parse(socket, datum)
      # this will discard any trailing lines from the previous response if any.
      line = nil
      status = 0
      while status.zero?
        line = socket.readline
        status = line[9, 3].to_i
        next unless interim_status?(status)

        # skip the headers of the interim response, the final one comes next
        nil until socket.readline.chomp.empty?
        status = 0
      end

      reason_phrase = line[13..-3] # -3 strips the trailing "\r\n"

      datum[:response] = {
        :body          => String.new,
        :cookies       => [],
        :host          => datum[:host],
        :scheme        => datum[:scheme],
        :method        => datum[:method],
        :headers       => Excon::Headers.new,
        :path          => datum[:path],
        :query         => datum[:query],
        :port          => datum[:port],
        :omit_default_port => datum[:omit_default_port],
        :status        => status,
        :status_line   => line,
        :reason_phrase => reason_phrase
      }

      unix_proxy = datum[:proxy] ? datum[:proxy][:scheme] == UNIX : false
      unless datum[:scheme] == UNIX || unix_proxy
        datum[:response].merge!(
          :remote_ip     => socket.remote_ip,
          :local_port    => socket.local_port,
          :local_address => socket.local_address
        )
      end

      parse_headers(socket, datum)

      unless (['HEAD', 'CONNECT'].include?(datum[:method].to_s.upcase)) || NO_ENTITY.include?(datum[:response][:status])

        if datum[:response][:headers].key?('Transfer-Encoding')
          encodings = Utils.split_header_value(datum[:response][:headers]['Transfer-Encoding'])
          if (encoding = encodings.last) && encoding.casecmp?('chunked')
            transfer_encoding_chunked = true
            if encodings.length == 1
              datum[:response][:headers].delete('Transfer-Encoding')
            else
              datum[:response][:headers]['Transfer-Encoding'] = encodings[0...-1].join(', ')
            end
          end
        end

        # use :response_block unless :expects would fail
        if (response_block = datum[:response_block])
          if datum[:middlewares].include?(Excon::Middleware::Expects) && datum[:expects] &&
                                !Array(datum[:expects]).include?(datum[:response][:status])
            response_block = nil
          end
        end

        # the body of a redirect that is followed is not part of the final one.
        # RedirectFollower sees this response only if it comes after ResponseParser
        if response_block &&
           datum[:middlewares].drop_while {|m| m != Excon::Middleware::ResponseParser }.include?(Excon::Middleware::RedirectFollower) &&
           Excon::Middleware::RedirectFollower.follow?(datum)
          response_block = ->(_chunk, _remaining, _total) {}
        end

        # without a :response_block (or when :expects would fail), buffer the body
        response_block ||= lambda { |chunk, _remaining, _total| datum[:response][:body] << chunk }

        if transfer_encoding_chunked
          while (chunk_size = socket.readline.chomp!.to_i(16)) > 0
            while chunk_size > 0
              chunk = socket.read([datum[:chunk_size], chunk_size].min) || raise(EOFError)
              chunk_size -= chunk.bytesize
              response_block.call(chunk, nil, nil)
            end
            new_line_size = 2 # 2 == "\r\n".length
            while new_line_size > 0
              chunk = socket.read(new_line_size) || raise(EOFError)
              new_line_size -= chunk.length
            end
          end
          parse_headers(socket, datum) # merge trailers into headers
        else
          if datum[:response][:headers].key?('Content-Length')
            content_length = datum[:response][:headers]['Content-Length'].to_i
          end

          if (remaining = content_length)
            while remaining > 0
              chunk = socket.read([datum[:chunk_size], remaining].min) || raise(EOFError)
              response_block.call(chunk, [remaining - chunk.bytesize, 0].max, content_length)
              remaining -= chunk.bytesize
            end
          else
            while (chunk = socket.read(datum[:chunk_size]))
              response_block.call(chunk, nil, nil)
            end
          end
        end
      end

      # set only when true, as middlewares may pass datum on to a new connection
      datum[:unread_body] = true if unread_body?(datum)
      datum
    end

    # Whether body bytes may be left on the socket, so that it can't be used
    # for another response. excon doesn't read the body of a 205, as servers
    # shouldn't send one, and some declare a length but send nothing. Unlike a
    # 204 or 304, though, a 205 is framed like any other response (RFC 9112
    # section 6.3), so only Content-Length: 0 says there is nothing to read.
    def self.unread_body?(datum)
      return false unless datum[:response][:status] == 205
      return false if ['HEAD', 'CONNECT'].include?(datum[:method].to_s.upcase)

      headers = datum[:response][:headers]
      headers.key?('Transfer-Encoding') || !/\A0+\z/.match?(headers['Content-Length'].to_s)
    end
    private_class_method :unread_body?

    # A server can send any number of 1xx responses before the final one (RFC
    # 9110, 15.2). 101 is final, as the connection isn't HTTP/1.1 after it.
    def self.interim_status?(status)
      status.between?(100, 199) && status != 101
    end
    private_class_method :interim_status?

    def self.parse_headers(socket, datum)
      last_key = nil
      until (data = socket.readline.chomp).empty?
        if !data.lstrip!.nil?
          raise Excon::Error::ResponseParse, 'malformed header' unless last_key
          # append to last_key's last value
          datum[:response][:headers][last_key] << ' ' << data.rstrip
        else
          key, value = data.split(':', 2)
          raise Excon::Error::ResponseParse, 'malformed header' unless value
          # add key/value or append value to existing values, in place so
          # repeated header names don't recopy the merged value each time
          if (existing = datum[:response][:headers][key])
            existing << ', ' << value.strip
          else
            datum[:response][:headers][key] = value.strip
          end
          if key.casecmp?('Set-Cookie')
            datum[:response][:cookies] << value.strip
          end
          last_key = key
        end
      end
    end

    def initialize(params={})
      @data = {
        :body     => ''
      }.merge(params)
      @data[:headers] = Excon::Headers.new.merge!(params[:headers] || {})

      @body          = @data[:body]
      @headers       = @data[:headers]
      @status        = @data[:status]
      @remote_ip     = @data[:remote_ip]
      @local_port    = @data[:local_port]
      @local_address = @data[:local_address]
    end

    def [](key)
      @data[key]
    end

    def params
      Excon.display_warning('Excon::Response#params is deprecated use Excon::Response#data instead.')
      data
    end

    def pp
      Excon::PrettyPrinter.pp($stdout, @data)
    end

    # Retrieve a specific header value. Header names are treated case-insensitively.
    # @param [String] name Header name
    def get_header(name)
      headers[name]
    end

  end # class Response
end # module Excon
