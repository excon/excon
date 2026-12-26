# frozen_string_literal: true
module Excon
  module Middleware
    class RedirectFollower < Excon::Middleware::Base
      CONTENT_HEADERS = %w[
        Content-Encoding
        Content-Language
        Content-Length
        Content-Location
        Content-Type
      ].freeze

      REDACTION_HEADERS = %w[
        Authorization
        Cookie
        Cookie2
        Host
        Proxy-Connection
        Proxy-Authorization
        X-API-Key
        X-Auth-Token
        X-CSRF-Token
        X-Session-ID
      ]

      def self.valid_parameter_keys
        [
          :redirects_remaining,
          :redirect_limit
        ]
      end

      def request_call(datum)
        datum[:redirects_remaining] ||= datum[:redirect_limit] ||
                                        Excon::DEFAULT_REDIRECT_LIMIT
        @stack.request_call(datum)
      end

      def get_header(datum, header)
        _, header_value = datum[:response][:headers].detect do |key, _|
          key.casecmp?(header)
        end
        header_value
      end

      def response_call(datum)
        if datum.has_key?(:response)
          case datum[:response][:status]
          when 301, 302, 303, 307, 308
            location = get_header(datum, 'Location')
            # Without a Location there is nowhere to go, so return the response as is
            return @stack.response_call(datum) unless location

            # A 301, 302 or 303 turns the request into a GET, except for a HEAD,
            # which stays a HEAD (RFC 9110 15.4.2-15.4.4) so no body is downloaded
            becomes_get = [301, 302, 303].include?(datum[:response][:status]) &&
                          !datum[:method].to_s.casecmp?('HEAD')

            # Otherwise the body is sent again, but the first request has already
            # read :request_block, so it has to be rewound
            resend_block = !becomes_get && datum.has_key?(:request_block)
            if resend_block && !datum[:request_block].respond_to?(:rewind)
              Excon.display_warning('Excon requests with a :request_block must implement #rewind to follow a redirect that sends the body again.')
              return @stack.response_call(datum)
            end

            if datum[:redirects_remaining] <= 0
              raise Excon::Errors::TooManyRedirects
            end

            datum[:redirects_remaining] -= 1

            uri_parser = datum[:uri_parser] || Excon.defaults[:uri_parser]

            base_uri = Excon::Utils.request_uri(datum)
            uri = uri_parser.join(base_uri, location)

            # delete old/redirect response and remote_ip
            datum.delete(:response)
            datum.delete(:remote_ip)

            params = datum.dup
            params.delete(:connection)
            params.delete(:password)
            params.delete(:stack)
            params.delete(:user)

            params[:headers] = datum[:headers].dup
            if becomes_get
              params[:method] = :get
              params.delete(:body)
              params.delete(:request_block)
              # The body is not sent again, so neither are the header fields describing
              # or framing it
              params[:headers].delete_if do |key, _|
                CONTENT_HEADERS.any? { |header| key.to_s.casecmp?(header) } ||
                  key.to_s.casecmp?('Transfer-Encoding')
              end
            end
            # drop sensitive headers in any casing
            params[:headers].delete_if do |key, _|
              REDACTION_HEADERS.any? { |header| key.to_s.casecmp?(header) }
            end
            params.merge!(
              :scheme     => uri.scheme || datum[:scheme],
              :host       => uri.host   || datum[:host],
              :hostname   => uri.hostname || datum[:hostname],
              :port       => uri.port   || datum[:port],
              :path       => uri.path,
              :query      => uri.query
            )

            params[:user] = Utils.unescape_uri(uri.user) if uri.user
            params[:password] = Utils.unescape_uri(uri.password) if uri.password

            params[:request_block].rewind if resend_block
            response = Excon::Connection.new(params).request
            datum.merge!({
              :remote_ip  => response.remote_ip,
              :response   => response.data
            })
          else
            @stack.response_call(datum)
          end
        else
          @stack.response_call(datum)
        end
      end
    end
  end
end
