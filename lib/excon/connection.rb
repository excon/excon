# frozen_string_literal: true

module Excon
  class Connection
    include Utils

    attr_reader :data

    def connection
      Excon.display_warning('Excon::Connection#connection is deprecated use Excon::Connection#data instead.')
      @data
    end
    def connection=(new_params)
      Excon.display_warning('Excon::Connection#connection= is deprecated. Use of this method may cause unexpected results.')
      @data = new_params
    end

    def params
      Excon.display_warning('Excon::Connection#params is deprecated use Excon::Connection#data instead.')
      @data
    end
    def params=(new_params)
      Excon.display_warning('Excon::Connection#params= is deprecated. Use of this method may cause unexpected results.')
      @data = new_params
    end

    def proxy
      Excon.display_warning('Excon::Connection#proxy is deprecated use Excon::Connection#data[:proxy] instead.')
      @data[:proxy]
    end
    def proxy=(new_proxy)
      Excon.display_warning('Excon::Connection#proxy= is deprecated. Use of this method may cause unexpected results.')
      @data[:proxy] = new_proxy
    end

    def logger
      if @data[:instrumentor] && @data[:instrumentor].respond_to?(:logger)
        @data[:instrumentor].logger
      end
    end
    def logger=(logger)
      @data[:instrumentor] = Excon::LoggingInstrumentor
      @data[:logger] = logger
    end

    # Initializes a new Connection instance
    # @param [Hash<Symbol, >] params One or more optional params
    # @option params [String] :body Default text to be sent over a socket. Only used if :body absent in Connection#request params
    # @option params [Hash<Symbol, String>] :headers The default headers to supply in a request. Only used if params[:headers] is not supplied to Connection#request
    # @option params [String] :host The destination host's reachable DNS name or IP, in the form of a String. IPv6 addresses must be wrapped (e.g. [::1]).  See URI#host.
    # @option params [String] :hostname Same as host, but usable for socket connections. IPv6 addresses must not be wrapped (e.g. ::1).  See URI#hostname.
    # @option params [String] :path Default path; appears after 'scheme://host:port/'. Only used if params[:path] is not supplied to Connection#request
    # @option params [Fixnum] :port The port on which to connect, to the destination host
    # @option params [Hash]   :query Default query; appended to the 'scheme://host:port/path/' in the form of '?key=value'. Will only be used if params[:query] is not supplied to Connection#request
    # @option params [String] :scheme The protocol; 'https' causes OpenSSL to be used
    # @option params [String] :socket The path to the unix socket (required for 'unix://' connections)
    # @option params [String] :ciphers Only use the specified SSL/TLS cipher suites; use OpenSSL cipher spec format e.g. 'HIGH:!aNULL:!3DES' or 'AES256-SHA:DES-CBC3-SHA'
    # @option params [String] :proxy Proxy server; e.g. 'http://myproxy.com:8888'
    # @option params [Fixnum] :retry_limit Set how many times to attempt a request, including the first attempt.  (Default 4)  Only applies to :idempotent requests.
    # @option params [Fixnum] :retry_interval Set how long to wait between retries. (Default 0)  Only applies to :idempotent requests.
    # @option params [Class] :instrumentor Responds to #instrument as in ActiveSupport::Notifications
    # @option params [String] :instrumentor_name Name prefix for #instrument events.  Defaults to 'excon'
    # @option params [Resolv, nil] :resolv_resolver A ready to use +Resolv+ resolver instance.
    # @option params [Class] :resolver_factory Const of the resolver factory.  Defaults to 'Excon::ResolverFactory'
    def initialize(params = {})
      @pid = Process.pid
      @sockets_mutex = Mutex.new
      @data = Excon.defaults.dup
      # merge does not deep-dup, so make sure headers is not the original
      @data[:headers] = @data[:headers].dup

      # the same goes for :middlewares
      @data[:middlewares] = @data[:middlewares].dup

      @data.merge!(params)
      validate_params(:connection, @data, @data[:middlewares])

      if @data.key?(:host) && !@data.key?(:hostname)
        Excon.display_warning('hostname is missing! For IPv6 support, provide both host and hostname: Excon::Connection#new(:host => uri.host, :hostname => uri.hostname, ...).')
        @data[:hostname] = @data[:host]
      end

      setup_proxy

      if ENV.has_key?('EXCON_STANDARD_INSTRUMENTOR')
        @data[:instrumentor] = Excon::StandardInstrumentor
      end

      if @data[:debug] || ENV.has_key?('EXCON_DEBUG')
        @data[:debug_request] = @data[:debug_response] = true
        @data[:instrumentor] = Excon::StandardInstrumentor
      end

      if @data[:scheme] == UNIX
        # 'uri' >= v0.12.0 returns an empty string instead of nil for no host.
        # So treat the parameter as present if and only if it is both non-nill and non-empty.
        if @data[:host] && !@data[:host].empty?
          raise ArgumentError, "The `:host` parameter should not be set for `unix://` connections.\n" +
                               "When supplying a `unix://` URI, it should start with `unix:/` or `unix:///`."
        elsif !@data[:socket]
          raise ArgumentError, 'You must provide a `:socket` for `unix://` connections'
        else
          @socket_key = "#{@data[:scheme]}://#{@data[:socket]}"
        end
      else
        if @data.key?(:host) && @data[:host].nil?
          raise Excon::Error::InvalidHost, "host is required for non-Unix connections; " \
                                                "the URL may be malformed (e.g. missing \"//\" after the scheme)"
        end
        @socket_key = "#{@data[:scheme]}://#{@data[:host]}#{port_string(@data)}"
      end
      reset
    end

    def error_call(datum)
      if datum[:error]
        raise(datum[:error])
      end
    end

    def request_call(datum)
      begin
        if datum.has_key?(:response)
          # we already have data from a middleware, so bail
          return datum
        else
          if include_unsafe_chars?(datum[:host].to_s)
            raise Excon::Errors::InvalidHost, "host #{datum[:host].inspect} contains unsafe \"\\0\", \"\\n\" or \"\\r\""
          end
          if include_unsafe_chars?(datum[:method].to_s)
            raise Excon::Errors::InvalidMethod, "method #{datum[:method].inspect} contains unsafe \"\\0\", \"\\n\" or \"\\r\""
          end
          if include_unsafe_chars?(datum[:path])
            raise Excon::Errors::InvalidPath, "path #{datum[:path].inspect} contains unsafe \"\\0\", \"\\n\" or \"\\r\""
          end
          query = query_string(datum)
          if include_unsafe_chars?(query)
            raise Excon::Errors::InvalidQuery, "query contains unsafe \"\\0\", \"\\n\" or \"\\r\""
          end

          # #requests checks once for all its requests, as responses to the
          # first ones may arrive while the others are sent
          reset_unless_reusable unless datum[:pipeline]
          socket(datum).data = datum
          # start with "METHOD /path"
          request = datum[:method].to_s.upcase + ' '
          if datum[:proxy] && datum[:scheme] != HTTPS
            request << datum[:scheme] << '://' << datum[:host] << port_string(datum)
          end

          request << datum[:path]

          # add query to path, if there is one
          request << query

          # finish first line with "HTTP/1.1\r\n"
          request << HTTP_1_1

          # excon writes the body, so it also sets the framing headers: a caller
          # Content-Length or Transfer-Encoding (in any letter case) that disagreed
          # with the bytes written would let the rest of the body be read as another
          # request. The headers are built in a copy, leaving datum[:headers] as the
          # caller gave them.
          # A middleware may have replaced the headers with a plain Hash.
          headers = request_headers(datum[:headers])
          caller_lengths = [headers.fetch('Content-Length', [])].flatten
          if headers.key?('Transfer-Encoding')
            # excon chunks a :request_block itself, so a matching header is harmless.
            value = headers['Transfer-Encoding']
            codings = [value].flatten.map { |coding| coding.to_s.strip }
            unless datum.key?(:request_block) && codings.size == 1 && codings.first.casecmp?('chunked')
              raise Excon::Error::InvalidHeaderValue,
                    "Transfer-Encoding #{value.inspect} is set by excon; " \
                    'pass :request_block to send a chunked body'
            end
          end
          headers = headers.except('Content-Length', 'Transfer-Encoding')

          if datum.has_key?(:request_block)
            headers['Transfer-Encoding'] = 'chunked'
          else
            body = datum[:body].is_a?(String) ? StringIO.new(datum[:body]) : datum[:body]

            # GET, HEAD and OPTIONS requests don't usually send bodies; if they don't, sending
            # Content-Length: 0 can cause issues (see RFC 9110 section 8.6).
            unless body.nil? && %w[GET HEAD OPTIONS].any? { |method| datum[:method].to_s.casecmp?(method) }
              content_length = body_size(body) || caller_content_length(caller_lengths) || 0
              headers['Content-Length'] = content_length
            end
          end

          # add headers to request
          request << Utils.headers_hash_to_s(headers)

          # add additional "\r\n" to indicate end of headers
          request << CR_NL

          if datum.has_key?(:request_block)
            socket(datum).write(request) # write out request + headers
            while true # write out body with chunked encoding
              chunk = datum[:request_block].call
              chunk = binary_encode(chunk)
              if chunk.length > 0
                socket(datum).write(chunk.length.to_s(16) << CR_NL << chunk << CR_NL)
              else
                socket(datum).write("0#{CR_NL}#{CR_NL}")
                break
              end
            end
          elsif body.nil?
            socket(datum).write(request) # write out request + headers
          else # write out body
            if body.respond_to?(:binmode) && !body.is_a?(StringIO)
              body.binmode
            end
            if body.respond_to?(:rewind)
              body.rewind  rescue nil
            end

            write_sized_body(datum, binary_encode(request), body, content_length)
          end
        end
      rescue => error
        case error
        when Excon::Errors::InvalidParameter, Excon::Errors::StubNotFound, Excon::Errors::Timeout
          raise(error)
        when Errno::EPIPE
          # Read whatever remains in the pipe to aid in debugging
          response = socket.read rescue ""
          error = Excon::Error.new(response + error.message)
          raise_socket_error(error)
        else
          raise_socket_error(error)
        end
      end

      datum
    end

    def response_call(datum)
      # ensure response_block is yielded to and body is empty from middlewares
      if datum.has_key?(:response_block) && !(datum[:response][:body].nil? || datum[:response][:body].empty?)
        response_body = datum[:response][:body].b
        datum[:response][:body] = ''
        content_length = remaining = response_body.bytesize
        while remaining > 0
          datum[:response_block].call(response_body.slice!(0, [datum[:chunk_size], remaining].min), [remaining - datum[:chunk_size], 0].max, content_length)
          remaining -= datum[:chunk_size]
        end
      end
      datum
    end

    # Sends the supplied request to the destination host.
    # @yield [chunk] @see Response#self.parse
    # @param [Hash<Symbol, >] params One or more optional params, override defaults set in Connection.new
    # @option params [String] :body text to be sent over a socket
    # @option params [Hash<Symbol, String>] :headers The default headers to supply in a request
    # @option params [String] :path appears after 'scheme://host:port/'
    # @option params [Hash]   :query appended to the 'scheme://host:port/path/' in the form of '?key=value'
    def request(params={}, &block)
      # Set once the socket is left fit for the next request. Leaving early
      # without passing through the rescue below (Timeout.timeout,
      # Thread#raise, Thread#kill, Interrupt, throw) can leave a request
      # half-written or a response unread on it, so ensure then resets it.
      socket_reusable = false

      # @data has defaults, merge in new params to override
      datum = @data.merge(params)

      # Set the deadline for the current request in order to determine when we have run out of time.
      # Only set when a request timeout has been defined.
      if datum[:timeout]
        datum[:deadline] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + datum[:timeout]
      end

      datum[:headers] = merge_request_headers(params[:headers])

      validate_params(:request, params, datum[:middlewares])
      # If the user passed in new middleware, we want to validate that the original connection parameters
      # are still valid with the provided middleware.
      if params[:middlewares]
        validate_params(:connection, @data, datum[:middlewares])
      end

      if datum[:user] || datum[:password]
        user, pass = Utils.unescape_uri(datum[:user].to_s), Utils.unescape_uri(datum[:password].to_s)
        datum[:headers]['Authorization'] ||= "Basic #{["#{user}:#{pass}"].pack('m').delete(Excon::CR_NL)}"
      end

      if datum[:scheme] == UNIX
        datum[:headers]['Host'] ||= ''
      else
        if datum[:host].nil?
          raise Excon::Error::InvalidHost, "host is required for non-Unix connections; " \
                                                "the URL may be malformed (e.g. missing \"//\" after the scheme)"
        end
        datum[:headers]['Host'] ||= datum[:host] + port_string(datum)
      end

      # default to GET if no method specified
      unless datum[:method]
        datum[:method] = :get
      end

      # if path is empty or doesn't start with '/', insert one
      unless datum[:path][0, 1] == '/'
        datum[:path] = datum[:path].dup.insert(0, '/')
      end

      if block_given?
        Excon.display_warning('Excon requests with a block are deprecated, pass :response_block instead.')
        datum[:response_block] = block
      end

      datum[:connection] = self

      datum[:stack] = datum[:middlewares].map do |middleware|
        lambda {|stack| middleware.new(stack)}
      end.reverse.inject(self) do |middlewares, middleware|
        middleware.call(middlewares)
      end
      datum = datum[:stack].request_call(datum)

      unless datum[:pipeline]
        datum = response(datum)

        if datum[:unread_body] || !datum[:persistent] || datum[:response][:status] == 101 ||
           connection_close?(datum[:response][:headers])
          reset
        end

        socket_reusable = true
        Excon::Response.new(datum[:response])
      else
        # the response is read later, by #requests
        socket_reusable = true
        datum
      end
    rescue => error
      reset
      socket_reusable = true

      # If we didn't get far enough to initialize datum and the middleware stack, just raise
      raise error if !datum

      datum[:error] = error
      if datum[:stack]
        datum[:stack].error_call(datum)
      else
        raise error
      end
    ensure
      reset unless socket_reusable
    end

    # Sends the supplied requests to the destination host using pipelining.
    # @param pipeline_params [Array<Hash>] An array of one or more optional params, override defaults set in Connection.new, see #request for details
    def requests(pipeline_params)
      # as in #request: reset unless every response was read
      socket_reusable = false

      pipeline_params.each {|params| params.merge!(:pipeline => true, :persistent => true) }
      pipeline_params.last[:persistent] = @data[:persistent]

      reset_unless_reusable
      datums = pipeline_params.map do |params|
        request(params)
      end

      unread_body = false
      responses = datums.each_with_index.map do |datum, index|
        datum = response(datum)
        unread_body = datum[:unread_body]
        if index < datums.length - 1
          if unread_body
            raise Excon::Error::Socket,
                  "can't read the pipelined responses after the #{datum[:response][:status]} response " \
                  "for path #{datum[:path].inspect}, as it may have a body"
          elsif datum[:response][:status] == 101
            raise Excon::Error::Socket,
                  "can't read the pipelined responses after the 101 response " \
                  "for path #{datum[:path].inspect}, as the connection switched protocols"
          end
        end
        Excon::Response.new(datum[:response])
      end

      if unread_body || !@data[:persistent] || responses.last.status == 101 ||
         connection_close?(responses.last[:headers])
        reset
      end

      socket_reusable = true
      responses
    ensure
      reset unless socket_reusable
    end

    # Sends the supplied requests to the destination host using pipelining in
    # batches of @limit [Numeric] requests. This is your soft file descriptor
    # limit by default, typically 256.
    # @param pipeline_params [Array<Hash>] An array of one or more optional params, override defaults set in Connection.new, see #request for details
    def batch_requests(pipeline_params, limit = nil)
      limit ||= Process.respond_to?(:getrlimit) ? Process.getrlimit(:NOFILE).first : 256
      responses = []

      pipeline_params.each_slice(limit) do |params|
        responses.concat(requests(params))
      end

      responses
    end

    def reset
      if (old_socket = sockets.delete(@socket_key))
        old_socket.close rescue nil
      end
    end

    # Generate HTTP request verb methods
    Excon::HTTP_VERBS.each do |method|
      class_eval <<-DEF, __FILE__, __LINE__ + 1
        def #{method}(params={}, &block)
          request(params.merge!(:method => :#{method}), &block)
        end
      DEF
    end

    def retry_limit=(new_retry_limit)
      Excon.display_warning('Excon::Connection#retry_limit= is deprecated, pass :retry_limit to the initializer.')
      @data[:retry_limit] = new_retry_limit
    end

    def retry_limit
      Excon.display_warning('Excon::Connection#retry_limit is deprecated, use Excon::Connection#data[:retry_limit].')
      @data[:retry_limit] ||= DEFAULT_RETRY_LIMIT
    end

    def inspect
      vars = instance_variables.inject({}) do |accum, var|
        accum.merge!(var.to_sym => instance_variable_get(var))
      end
      vars[:'@data'] = Utils.redact(vars[:'@data'])
      inspection = '#<Excon::Connection:'
      inspection += (object_id << 1).to_s(16)
      vars.each do |key, value|
        inspection += " #{key}=#{value.inspect}"
      end
      inspection += '>'
      inspection
    end

    def valid_request_keys(middlewares)
      valid_middleware_keys(middlewares) + Excon::VALID_REQUEST_KEYS
    end

    private

    # Keep the request's spelling when it overrides a connection default.
    # Reserve the first position for Host (RFC 7230, section 5.4).
    def merge_request_headers(headers)
      overrides = request_headers(headers)
      defaults = request_headers(@data[:headers])
      host = overrides.key?('Host') ? overrides.slice('Host') : defaults.slice('Host')
      host['Host'] = nil if host.empty?
      Headers.new.update(host, defaults.reject { |key, _| overrides.key?(key) }, overrides)
    end

    # True if the server closes the connection after the response with these
    # headers. Connection is a list, so "close" can come with other options.
    def connection_close?(headers)
      split_header_value(Utils.response_headers(headers)['Connection']).any? { |option| option.strip.casecmp?('close') }
    end

    # The byte size of a request body, or nil if it can't be known up front:
    # a pipe, FIFO, device, or socket reports a size of 0 whatever it holds.
    def body_size(body)
      if body.nil?
        0
      elsif body.respond_to?(:stat)
        # File, Tempfile, IO
        stat = body.stat
        return nil unless stat.file?

        body.respond_to?(:size) ? body.size : stat.size
      elsif body.respond_to?(:size)
        # StringIO, etc.
        body.size
      end
    end

    # A Content-Length given by the caller, used only for a body whose size
    # can't be known, so it must be a single non-negative integer.
    def caller_content_length(values)
      return nil if values.empty?

      # Content-Length = 1*DIGIT (RFC 9110 section 8.6), around optional whitespace
      lengths = values.map { |value| value.to_s.strip.match?(/\A\d+\z/) ? value.to_s.to_i : nil }
      if lengths.include?(nil) || lengths.uniq.size > 1
        raise Excon::Error::InvalidHeaderValue,
              "Content-Length #{values.map(&:to_s).inspect} is not a single non-negative integer"
      end

      lengths.first
    end

    # Write request + headers and at most content_length bytes of body, so a
    # longer body can't spill into another request. Raise if the body is shorter.
    def write_sized_body(datum, request, body, content_length)
      remaining = content_length

      # if request + headers is less than chunk size, fill with body
      if remaining.positive?
        chunk = read_body(body, (datum[:chunk_size] - request.length).clamp(1, remaining), content_length)
      end
      if chunk
        remaining -= chunk.bytesize
        socket(datum).write(request << chunk)
      else
        socket(datum).write(request) # write out request + headers
      end

      while remaining.positive? && (chunk = read_body(body, [datum[:chunk_size], remaining].min, content_length))
        remaining -= chunk.bytesize
        socket(datum).write(chunk)
      end

      if remaining.positive?
        raise Excon::Error::InvalidBody, "body ended #{remaining} bytes short of Content-Length #{content_length}"
      end
    end

    # Read at most length bytes of body. If #read returns more, as one that
    # ignores its argument would, raise before any of them are written.
    def read_body(body, length, content_length)
      chunk = body.read(length)
      return nil if chunk.nil?

      chunk = binary_encode(chunk)
      if chunk.bytesize > length
        raise Excon::Error::InvalidBody,
              "body#read(#{length}) returned #{chunk.bytesize} bytes, more than Content-Length #{content_length} allows"
      end

      chunk
    end

    def valid_middleware_keys(middlewares)
      middlewares.flat_map do |middleware|
        if middleware.respond_to?(:valid_parameter_keys)
          middleware.valid_parameter_keys
        else
          Excon.display_warning(
            "Excon middleware #{middleware} does not define #valid_parameter_keys"
          )
          []
        end
      end
    end

    def validate_params(validation, params, middlewares)
      valid_keys = case validation
      when :connection
        valid_middleware_keys(middlewares) + Excon::VALID_CONNECTION_KEYS
      when :request
        valid_request_keys(middlewares)
      else
        raise ArgumentError.new("Invalid validation type '#{validation}'")
      end

      # a chunk_size of 0 (or less) makes reads return "" forever instead of
      # making progress, so reject it before anything is sent
      if params.key?(:chunk_size)
        chunk_size = params[:chunk_size]
        unless chunk_size.is_a?(Integer) && chunk_size.positive?
          raise Excon::Error::InvalidParameter,
                "chunk_size must be a positive integer, got #{chunk_size.inspect}"
        end
      end

      if validation == :connection && params[:omit_default_port] != true
        Excon.display_warning(
          'The `omit_default_port` connection option is deprecated, please use `include_default_port` instead.'
        )
      end

      invalid_keys = params.keys - valid_keys
      # @data also holds excon's own defaults, so only warn about keys that were changed from them
      if validation == :connection
        invalid_keys.reject! { |key| Excon::DEFAULTS.key?(key) && params[key] == Excon::DEFAULTS[key] }
      end
      unless invalid_keys.empty?
        Excon.display_warning("Invalid Excon #{validation} keys: #{invalid_keys.map(&:inspect).join(', ')}")

        if validation == :request
          deprecated_keys = invalid_keys & Excon::DEPRECATED_VALID_REQUEST_KEYS.keys
          mw_msg = deprecated_keys.map do |k|
            "#{k}: #{Excon::DEPRECATED_VALID_REQUEST_KEYS[k]}"
          end.join(', ')
          Excon.display_warning(
            "The following request keys are only valid with the associated middleware: #{mw_msg}"
          )
        end
      end
    end

    def response(datum={})
      # A response set by the mock or another middleware carries a plain Hash.
      # Copy it and its headers, so the middleware's own objects are left alone.
      if datum[:response]
        datum[:response] = datum[:response].merge(:headers => Utils.response_headers(datum[:response][:headers]).dup)
      end
      datum[:stack].response_call(datum)
    rescue => error
      case error
      when Excon::Errors::HTTPStatusError, Excon::Errors::Timeout, Excon::Errors::TooManyRedirects
        raise(error)
      else
        raise_socket_error(error)
      end
    end

    def socket(datum = @data)
      unix_proxy = datum[:proxy] ? datum[:proxy][:scheme] == UNIX : false
      sockets[@socket_key] ||= if datum[:scheme] == UNIX || unix_proxy
        Excon::UnixSocket.new(datum)
      elsif datum[:socks5_proxy]
        # SOCKS5 proxy - use appropriate socket based on target scheme
        if datum[:ssl_uri_schemes].include?(datum[:scheme])
          Excon::SOCKS5SSLSocket.new(datum)
        else
          Excon::SOCKS5Socket.new(datum)
        end
      elsif datum[:ssl_uri_schemes].include?(datum[:scheme])
        Excon::SSLSocket.new(datum)
      else
        Excon::Socket.new(datum)
      end
    end

    # Closes a socket kept from an earlier request if it can't be used again, so
    # that the next request opens a new one.
    def reset_unless_reusable
      kept_socket = sockets[@socket_key]
      reset if kept_socket && !kept_socket.reusable?
    end

    def sockets
      # Threads sharing this connection all read and write @_excon_sockets.
      # On a Ruby without a GVL (JRuby) concurrent updates can lose another
      # thread's entry, so that thread opens a new socket mid-request.
      @sockets_mutex.synchronize do
        if @pid != Process.pid
          @_excon_sockets&.clear # GC will take care of closing sockets
          @pid = Process.pid
        end

        if @data[:thread_safe_sockets]
          @_excon_sockets ||= ObjectSpace::WeakKeyMap.new

          # Threads or fibers sharing one socket would interleave their
          # requests and could read each other's responses, so each fiber
          # (and so each thread, through its root fiber) gets its own sockets.
          @_excon_sockets[Fiber.current] ||= {}
        else
          @_excon_sockets ||= {}.compare_by_identity
        end
      end
    end

    def raise_socket_error(error)
      # already a Socket error (e.g. from a proxy handshake): wrapping it
      # again would add nothing but its class name to the message
      if error.is_a?(Excon::Error::Socket)
        raise(error)
      elsif error.message.include?('certificate verify failed')
        raise(Excon::Errors::CertificateError.new(error))
      else
        raise(Excon::Errors::SocketError.new(error))
      end
    end

    def proxy_match_host_port(host, port)
        host_match = if host.is_a? IPAddr
                       begin
                         host.include? @data[:host]
                       rescue IPAddr::Error
                         false
                       end
                     elsif host == '*'
                       true
                     else
                       /(^|\.)#{Regexp.escape(host)}$/i.match(@data[:host])
                     end
        host_match && (port.nil? || port.to_i == @data[:port])
    end

    def proxy_from_env
      if (no_proxy_env = ENV['no_proxy'] || ENV['NO_PROXY'])
        # an IPv6 address may be in brackets, and has to be if a port follows it
        no_proxy_list = no_proxy_env.scan(/\s*(?:\[([\dA-Fa-f:\/]+)\]|((?:\h*:){2}[\h:.\/]*)|\*?\.?([^\s,:]+))(?::(\d+))?\s*/i).map { |bracketed, ipv6, host, port|
          if (address = bracketed || ipv6)
            begin
              [IPAddr.new(address), port]
            rescue IPAddr::Error
              nil
            end
          else
            begin
              [IPAddr.new(host), port]
            rescue IPAddr::Error
              [host, port]
            end
          end
        }.reject { |e| e.nil? || e[0].nil? }
      end

      unless no_proxy_env && no_proxy_list.index { |h| proxy_match_host_port(h[0], h[1]) }
        if @data[:scheme] == HTTPS && (ENV.has_key?('https_proxy') || ENV.has_key?('HTTPS_PROXY'))
          @data[:proxy] = ENV['https_proxy'] || ENV['HTTPS_PROXY']
        elsif (http_proxy = http_proxy_from_env)
          @data[:proxy] = http_proxy
        end
      end
    end

    # Under CGI (REQUEST_METHOD is set), the server puts a request's Proxy
    # header in HTTP_PROXY, so an attacker could pick the proxy ("httpoxy").
    # There, like Ruby's URI::Generic#find_proxy, trust only a lowercase
    # http_proxy that can't be the header, falling back to CGI_HTTP_PROXY.
    def http_proxy_from_env
      return ENV['http_proxy'] || ENV.fetch('HTTP_PROXY', nil) unless ENV.key?('REQUEST_METHOD')

      entries = ENV.to_hash.select { |key, _| key.casecmp?('http_proxy') }
      # With one entry, ENV may be case-insensitive (Windows), where
      # http_proxy and HTTP_PROXY are the same variable, so trust it only if
      # it can't be read as HTTP_PROXY. More than one means they're distinct.
      http_proxy = entries['http_proxy'] if entries.length > 1 || ENV.fetch('HTTP_PROXY', nil).nil?
      http_proxy || ENV.fetch('CGI_HTTP_PROXY', nil)
    end

    def setup_proxy
      if @data[:disable_proxy]
        if @data[:proxy]
          raise ArgumentError, "`:disable_proxy` parameter and `:proxy` parameter cannot both be set at the same time."
        end
        return
      end

      return if @data[:scheme] == UNIX

      proxy_from_env

      case @data[:proxy]
      when nil
        @data.delete(:proxy)
      when ''
        @data.delete(:proxy)
      when Hash
        # no processing needed
      when String, URI
        uri = if @data[:proxy].is_a?(String)
          uri_parser = @data[:uri_parser] || Excon.defaults[:uri_parser]
          uri_parser.parse(@data[:proxy])
        else
          @data[:proxy]
        end
        @data[:proxy] = {
          :host       => uri.host,
          :hostname   => uri.hostname,
          # path is only sensible for a Unix socket proxy
          :path       => uri.scheme == UNIX ? uri.path : nil,
          :port       => uri.port,
          :scheme     => uri.scheme,
        }
        if uri.password
          @data[:proxy][:password] = uri.password
        end
        if uri.user
          @data[:proxy][:user] = uri.user
        end
        if @data[:ssl_proxy_headers] && !@data[:ssl_uri_schemes].include?(@data[:scheme])
          raise ArgumentError, "The `:ssl_proxy_headers` parameter should only be used with HTTPS requests."
        end
        if @data[:proxy][:scheme] == UNIX
          # URI.parse might return empty string for security reasons.
          @data[:proxy][:host] = nil if @data[:proxy][:host] == ""
          if @data[:proxy][:host]
            raise ArgumentError, "The `:host` parameter should not be set for `unix://` proxies.\n" +
                                 "When supplying a `unix://` URI, it should start with `unix:/` or `unix:///`."
          end
          if @data[:ssl_uri_schemes].include?(@data[:scheme])
            Excon.display_warning("A `unix://` proxy cannot carry an `#{@data[:scheme]}://` request. " +
                                  "Excon has no TLS support over a Unix socket, so the request is sent to the proxy in plain text.")
          end
        else
          unless uri.host && uri.port && uri.scheme
            raise Excon::Errors::ProxyParse, "Proxy is invalid"
          end
        end
      else
        raise Excon::Errors::ProxyParse, "Proxy is invalid"
      end

      if @data[:proxy].is_a?(Hash) && @data[:proxy][:scheme] == 'https'
        Excon.display_warning("An `https://` proxy is not supported: Excon connects to the proxy over plain TCP, " +
                              "so the CONNECT request and any proxy credentials are sent unencrypted.")
      end

      if @data.has_key?(:proxy) && @data[:scheme] == 'http'
        @data[:headers] = request_headers(@data[:headers].to_h)
        @data[:headers]['Proxy-Connection'] ||= 'Keep-Alive'
        # https credentials happen in handshake
        if @data[:proxy].has_key?(:user) || @data[:proxy].has_key?(:password)
          user, pass = Utils.unescape_form(@data[:proxy][:user].to_s), Utils.unescape_form(@data[:proxy][:password].to_s)
          auth = ["#{user}:#{pass}"].pack('m').delete(Excon::CR_NL)
          @data[:headers]['Proxy-Authorization'] = "Basic #{auth}"
        end
      end
    end
  end
end
