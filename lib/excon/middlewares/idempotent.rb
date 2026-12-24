# frozen_string_literal: true
require 'set'

module Excon
  module Middleware
    class Idempotent < Excon::Middleware::Base
      def self.valid_parameter_keys
        [
          :idempotent,
          :retries_remaining,
          :retry_errors,
          :retry_interval,
          :retry_limit
        ]
      end

      def request_call(datum)
        datum[:retries_remaining] ||= datum[:retry_limit]
        @stack.request_call(datum)
      end

      def error_call(datum)
        if datum[:idempotent]
          if datum.has_key?(:request_block)
            if datum[:request_block].respond_to?(:rewind)
              datum[:request_block].rewind
            else
              Excon.display_warning('Excon requests with a :request_block must implement #rewind in order to be :idempotent.')
              datum[:idempotent] = false
            end
          end
          if datum.has_key?(:response_block) && datum[:response_block].respond_to?(:rewind)
            datum[:response_block].rewind
          end
          if datum.has_key?(:pipeline)
            Excon.display_warning("Excon requests can not be :idempotent when pipelining.")
            datum[:idempotent] = false
          end
        end

        if datum[:idempotent] && datum[:retry_errors].any? { |ex| datum[:error].is_a?(ex) } &&
           datum[:retries_remaining] > 1 && !undecodable_response?(datum[:error])

          sleep(datum[:retry_interval]) if datum[:retry_interval]

          # reduces remaining retries, reset connection, and restart request_call
          datum[:retries_remaining] -= 1
          connection = datum.delete(:connection)
          valid_keys = Set.new(connection.valid_request_keys(datum[:middlewares]))
          datum.select! {|key, _| valid_keys.include?(key) }
          connection.request(datum)
        else
          @stack.error_call(datum)
        end
      end

      private

      # True for a response that arrived but can't be decoded: the same request
      # would most likely get the same response. A gzip body that ends early
      # (Zlib::GzipFile::NoFooter, or a plain Zlib::GzipFile::Error) or a
      # deflate body that does (Zlib::BufError) is not included, as that is
      # also what a dropped connection looks like.
      def undecodable_response?(error)
        return false unless error.is_a?(Excon::Error::Socket)

        case error.socket_error
        when Excon::Error::ResponseParse, Zlib::DataError, Zlib::GzipFile::CRCError, Zlib::GzipFile::LengthError
          true
        else
          false
        end
      end
    end
  end
end
