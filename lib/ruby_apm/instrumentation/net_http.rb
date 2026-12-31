require "net/http"
require "openssl"

module RubyAPM
  module Instrumentation
    # Outbound HTTP made with Net::HTTP (and libraries built on it: Faraday's
    # default adapter, HTTParty, ActiveResource, most SDKs).
    #
    # A call has failed when the dependency answered 5xx or did not answer:
    # timeout, refused, reset. That is counted on the segment, so it reaches
    # the metrics even when the app rescues the error and nothing is traced.
    module NetHttp
      # Errors that mean no response arrived.
      NO_RESPONSE = [Timeout::Error, IOError, SystemCallError, SocketError, OpenSSL::SSL::SSLError,
                     Net::HTTPBadResponse].freeze
      # Errors that mean a response was cut off after its status arrived. Kept
      # narrower: the caller's response block runs then, and its own errors
      # (a full disk, a closed file) say nothing about the dependency.
      CUT_OFF = [Net::ReadTimeout, Net::WriteTimeout, EOFError, Errno::ECONNRESET, Errno::ECONNABORTED,
                 Errno::EPIPE, Errno::ETIMEDOUT, OpenSSL::SSL::SSLError].freeze

      module Request
        def request(req, body = nil, &block)
          txn = Transaction.current
          # Unstarted connections re-enter #request from inside #start.
          return super unless txn && started?

          segment = txn.start_segment(Subscribers::Names.get("External", address, req.method), :external)
          status = error = nil
          # Note the status before the caller's block runs: the block may
          # raise or return out of the request.
          if block
            caller_block = block
            block = proc do |res|
              status = res.code
              caller_block.call(res)
            end
          end
          outer = @ruby_apm_in_request
          @ruby_apm_in_request = true
          begin
            response = super(req, body, &block)
            status = response.code
            response
          rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised
            error = e
            raise
          ensure
            @ruby_apm_in_request = outer
            segment.failed = NetHttp.failed?(status, error)
            txn.finish_segment(segment)
            if segment.in_tree
              path = Redact.outbound_path(req.path.to_s.split('?').first)
              segment.attrs = { "url" => "#{ruby_apm_origin}#{path}", "status" => status }
                              .merge(NetHttp.failure_attrs(status, error))
            end
          end
        end

        private

        # A connection that cannot be opened in Net::HTTP.start never reaches
        # #request, so it is recorded here as a failed call. Successful
        # connects, and reconnects made during a request, are not calls.
        def connect
          txn = Transaction.current
          return super if !txn || @ruby_apm_in_request

          started = RubyAPM.clock
          begin
            super
          rescue Exception => e # rubocop:disable Lint/RescueException -- re-raised
            if NetHttp.failed?(nil, e)
              segment = txn.start_segment(Subscribers::Names.get("External", address, "CONNECT"), :external, start: started)
              segment.failed = true
              txn.finish_segment(segment)
              if segment.in_tree
                segment.attrs = { "url" => ruby_apm_origin, "status" => nil }.merge(NetHttp.failure_attrs(nil, e))
              end
            end
            raise
          end
        end

        def ruby_apm_origin
          "#{use_ssl? ? 'https' : 'http'}://#{address}:#{port}"
        end
      end

      module_function

      # +status+ is the response code, nil if none arrived; +error+ is what the
      # call raised, if anything.
      def failed?(status, error)
        status.to_i >= 500 || broke?(status, error)
      end

      # Whether +error+ is the dependency's failure to answer, as opposed to
      # nothing raised or an error of the caller's own.
      def broke?(status, error)
        return false unless error
        return CUT_OFF.any? { |k| error.is_a?(k) } if status

        # Timeout.timeout around the call unwinds with an ExitException on
        # some versions of the timeout library.
        NO_RESPONSE.any? { |k| error.is_a?(k) } || error.class.name == "Timeout::ExitException"
      end

      # What a trace says about a failed call: nothing for a good one. Only
      # the class of the exception is sent, as messages can carry personal data.
      def failure_attrs(status, error)
        return {} unless failed?(status, error)
        return { "failed" => true } unless broke?(status, error)

        # The app sees Timeout::Error, not the internal class that unwinds to it.
        name = error.class.name == "Timeout::ExitException" ? "Timeout::Error" : error.class.name
        { "failed" => true, "error" => name }
      end

      def install!
        return if @installed
        ::Net::HTTP.prepend(Request)
        @installed = true
      end
    end
  end
end
