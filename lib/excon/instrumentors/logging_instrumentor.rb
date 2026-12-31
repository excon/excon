module Excon
  class LoggingInstrumentor

    # Stand-in for Logger.new($stderr), matching Logger's default format, so
    # excon does not need to depend on the logger gem.
    module StderrLogger
      def self.info(message)
        timestamp = Time.now.strftime('%Y-%m-%dT%H:%M:%S.%6N')
        $stderr.write("I, [#{timestamp} ##{Process.pid}]  INFO -- : #{message}\n")
      end
    end

    def self.instrument(name, params = {})
      params = params.dup

      logger = params[:logger] || StderrLogger

      # reduce duplication/noise of output
      params.delete(:connection)
      params.delete(:stack)

      params = Utils.redact(params)

      event = name.split('.').last
      # a retry is a request sent again, so datum is logged the same way
      if %w[request retry].include?(event)
        info = "#{event}: " + params[:scheme] + "://" + File.join(params[:host], params[:path])

        if params[:query]
          info << "?"

          if params[:query].is_a?(Hash)
            info << params[:query].to_a.map { |key,value| "#{key}=#{value}" }.join('&')
          else
            info << params[:query]
          end
        end
      else
        if params[:body]
          info = "#{event}: " + params[:body]
        end
      end

      logger.info(info) if info

      yield if block_given?
    end
  end
end
