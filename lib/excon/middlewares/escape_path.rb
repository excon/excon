# frozen_string_literal: true
module Excon
  module Middleware
    class EscapePath < Excon::Middleware::Base
      def request_call(datum)
        # Keep existing %HH escapes, which can encode reserved characters such as '/'.
        datum[:path] = Excon::Utils.escape_uri(datum[:path]).gsub(/%25(?=[0-9a-f]{2})/i, '%')
        @stack.request_call(datum)
      end
    end
  end
end
