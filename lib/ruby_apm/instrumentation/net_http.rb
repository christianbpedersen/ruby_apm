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
            path = Redact.outbound_path(req.path.to_s.split('?').first)
            if segment.in_tree
              segment.attrs = { "url" => "#{use_ssl? ? 'https' : 'http'}://#{address}:#{port}#{path}",
                                "status" => status }
            end
            NetHttp.breadcrumb(txn, req.method, address, path, status, segment.failed)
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
              NetHttp.breadcrumb(txn, "CONNECT", address, nil, nil, true)
            end
            raise
          end
        end
      end

      module_function

      # +status+ is the response code, nil if none arrived; +error+ is what the
      # call raised, if anything.
      def failed?(status, error)
        return true if status.to_i >= 500
        return false unless error
        return CUT_OFF.any? { |k| error.is_a?(k) } if status

        # Timeout.timeout around the call unwinds with an ExitException on
        # some versions of the timeout library.
        NO_RESPONSE.any? { |k| error.is_a?(k) } || error.class.name == "Timeout::ExitException"
      end

      def breadcrumb(txn, method, host, path, status, failed)
        status = status&.to_i
        level = if failed then "error"
                elsif status.to_i >= 400 then "warning"
                else "info"
                end
        host = Redact.utf8(host)
        path &&= Redact.utf8(path)
        data = { "method" => method, "host" => host, "path" => path, "status" => status }.compact
        txn.add_breadcrumb("http", "#{method} #{host}#{path} #{status || '(no response)'}", level: level, data: data)
      rescue StandardError => e
        Subscribers.warn(e)
      end

      def install!
        return if @installed
        ::Net::HTTP.prepend(Request)
        @installed = true
      end
    end
  end
end
