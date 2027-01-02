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
        Transfer-Encoding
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

      # Whether #response_call follows a response just read from a socket
      def self.follow?(datum)
        location = datum[:response][:headers]['Location'].to_s
        [301, 302, 303, 307, 308].include?(datum[:response][:status]) &&
          !location.strip.empty? &&
          (datum[:scheme] == UNIX || !location.match?(/\A#{UNIX}:/i)) &&
          !unrewindable_block?(datum)
      end

      # A 301, 302 or 303 turns the request into a GET, except for a HEAD,
      # which stays a HEAD (RFC 9110 15.4.2-15.4.4) so no body is downloaded
      def self.becomes_get?(datum)
        [301, 302, 303].include?(datum[:response][:status]) &&
          !datum[:method].to_s.casecmp?('HEAD')
      end

      # Unless the request becomes a GET, the body is sent again, but the first
      # request has already read :request_block, so it has to be rewound
      def self.unrewindable_block?(datum)
        !becomes_get?(datum) && datum.has_key?(:request_block) &&
          !datum[:request_block].respond_to?(:rewind)
      end

      def request_call(datum)
        datum[:redirects_remaining] ||= datum[:redirect_limit] ||
                                        Excon::DEFAULT_REDIRECT_LIMIT
        @stack.request_call(datum)
      end

      def get_header(datum, header)
        Utils.response_headers(datum[:response][:headers])[header]
      end

      def response_call(datum)
        if datum.has_key?(:response)
          case datum[:response][:status]
          when 301, 302, 303, 307, 308
            location = get_header(datum, 'Location')
            # Without a Location there is nowhere to go, so return the response as is.
            # An empty one would resolve to the request URI and usually be
            # re-requested until the redirect limit ran out.
            return @stack.response_call(datum) if location.to_s.strip.empty?

            uri_parser = datum[:uri_parser] || Excon.defaults[:uri_parser]

            # For a UNIX socket, request_uri has the socket's file path before the
            # request path, so a relative Location would resolve to a path under it
            base_uri = if datum[:scheme] == UNIX
                         "#{UNIX}://#{datum[:path]}#{Utils.query_string(datum)}"
                       else
                         Utils.request_uri(datum)
                       end
            uri = uri_parser.join(base_uri, location)

            # Only a service on the UNIX socket may redirect to it. Otherwise a
            # remote host could choose a request to send to a local service.
            to_unix = uri.scheme.to_s.casecmp?(UNIX)
            if to_unix && datum[:scheme] != UNIX
              Excon.display_warning("Excon did not follow a redirect from #{datum[:scheme]}:// to unix://, as only a service on a UNIX socket may redirect to it.")
              return @stack.response_call(datum)
            end

            if RedirectFollower.unrewindable_block?(datum)
              Excon.display_warning('Excon requests with a :request_block must implement #rewind to follow a redirect that sends the body again.')
              return @stack.response_call(datum)
            end

            if datum[:redirects_remaining] <= 0
              raise Excon::Errors::TooManyRedirects
            end

            datum[:redirects_remaining] -= 1
            becomes_get = RedirectFollower.becomes_get?(datum)

            # delete old/redirect response and remote_ip
            datum.delete(:response)
            datum.delete(:remote_ip)

            params = datum.dup
            params.delete(:connection)
            params.delete(:password)
            params.delete(:socket) unless to_unix
            params.delete(:stack)
            params.delete(:user)

            drop = REDACTION_HEADERS
            if becomes_get
              params[:method] = :get
              params.delete(:body)
              params.delete(:request_block)
              drop += CONTENT_HEADERS
            end
            params[:headers] = Utils.request_headers(datum[:headers]).except(*drop)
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

            params[:request_block].rewind if params.has_key?(:request_block)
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
