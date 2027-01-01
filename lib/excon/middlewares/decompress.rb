# frozen_string_literal: true

module Excon
  module Middleware
    class Decompress < Excon::Middleware::Base
      INFLATE_ZLIB_OR_GZIP  = 47 # Zlib::MAX_WBITS + 32
      INFLATE_RAW           = -15 # Zlib::MAX_WBITS * -1

      def self.valid_parameter_keys
        [:decompression_limit]
      end

      def request_call(datum)
        unless datum.key?(:response_block)
          headers = datum[:headers] = Utils.request_headers(datum[:headers])
          headers['Accept-Encoding'] = 'deflate, gzip' if headers['Accept-Encoding'].to_s.empty?
        end
        @stack.request_call(datum)
      end

      def response_call(datum)
        body = datum[:response][:body]
        headers = datum[:response][:headers] = Utils.response_headers(datum[:response][:headers])
        if !(datum.key?(:response_block) || body.nil? || body.empty?) && headers.key?('Content-Encoding')
          limit = datum.fetch(:decompression_limit, Excon::DEFAULT_DECOMPRESSION_LIMIT)
          validate_limit(limit)
          encodings = Utils.split_header_value(headers['Content-Encoding'])
          if encodings&.last&.casecmp?('deflate')
            datum[:response][:body] = begin
              inflate(body, INFLATE_ZLIB_OR_GZIP, limit)
            rescue Zlib::DataError # fallback to raw on error
              inflate(body, INFLATE_RAW, limit)
            end
            encodings.pop
          elsif encodings&.last&.casecmp?('gzip') || encodings&.last&.casecmp?('x-gzip')
            datum[:response][:body] = gunzip(body, limit)
            encodings.pop
          end
          headers['Content-Encoding'] = encodings.join(', ')
        end
        @stack.response_call(datum)
      end

      private

      def inflate(body, window_bits, limit)
        inflater = Zlib::Inflate.new(window_bits)
        decoded = String.new(encoding: Encoding::BINARY)
        inflater.inflate(body) do |chunk|
          check_limit(decoded.bytesize + chunk.bytesize, limit)
          decoded << chunk
        end
        # GzipReader checks this itself
        raise Zlib::BufError, 'unexpected end of deflate data' unless inflater.finished?

        decoded
      ensure
        inflater&.close
      end

      def gunzip(body, limit)
        io = StringIO.new(body)
        decoded = ''.b
        loop do
          chunk = read_gzip_member(io, limit && (limit - decoded.bytesize))
          check_limit(decoded.bytesize + chunk.bytesize, limit)
          decoded = decoded.empty? ? chunk : decoded << chunk
          break unless gzip_member_at?(body, io.pos)
        end
        decoded
      end

      def gzip_member_at?(body, offset)
        body.getbyte(offset) == 0x1f && body.getbyte(offset + 1) == 0x8b
      end

      def read_gzip_member(io, remaining)
        reader = Zlib::GzipReader.new(io)
        chunk = remaining.nil? ? reader.read : reader.read(remaining + 1)
        # The reader may have buffered the start of the next gzip member.
        io.pos -= reader.unused.bytesize if reader.unused
        chunk || ''.b
      ensure
        reader&.finish
      end

      def check_limit(size, limit)
        return if limit.nil? || size <= limit

        raise Excon::Error::ResponseParse,
              "decompressed response exceeds #{limit}-byte decompression_limit"
      end

      def validate_limit(limit)
        return if limit.nil? || (limit.is_a?(Integer) && !limit.negative?)

        raise Excon::Error::InvalidParameter,
              'decompression_limit must be a non-negative integer or nil'
      end
    end
  end
end
