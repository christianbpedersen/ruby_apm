module RubyAPM
  # Outermost middleware: opens the web transaction so middleware time, routing
  # and controller work are all measured, and records exceptions escaping Rails.
  class Middleware
    def initialize(app)
      @app = app
    end

    def call(env)
      # The Railtie inserts this middleware in every environment; it does
      # nothing unless the agent actually started (enabled with an API key).
      return @app.call(env) unless RubyAPM.started?
      return @app.call(env) if Transaction.current || RubyAPM.config.ignored_path?(env["PATH_INFO"].to_s)

      txn = Transaction.new(type: :web, uri: Redact.path(env["PATH_INFO"]))
      txn.queue_time = queue_time(env, txn.started_at)
      Transaction.current = txn
      request = RequestInfo.snapshot(env)
      status = nil
      begin
        status, headers, body = @app.call(env)
        [status, headers, body]
      rescue Exception => e # rubocop:disable Lint/RescueException
        txn.error ||= e
        status = 500
        raise
      ensure
        Transaction.current = nil
        txn.status ||= status.to_i if status
        explain_server_error(env, txn)
        # Only errors send it, so successful requests skip the filtering.
        txn.request = RequestInfo.build(request, env) if txn.error || txn.handled_errors.any?
        txn.name ||= fallback_name(env, txn.status)
        txn.finish
        RubyAPM.record(txn)
      end
    end

    # Stands in for the exception when a request ends in a 5xx that nothing
    # raised past this middleware: the app rescued it and rendered an error,
    # or set the status itself. Grouped as "HTTP 500" etc.
    ServerErrorResponse = Struct.new(:status) do
      def to_s = "HTTP #{status}"
      def message = "Responded #{status} without an exception reaching RubyAPM (rescued and rendered, or set by the app)"
    end

    private

    # Rails' ShowExceptions catches exceptions deeper in the stack, renders the
    # error page and leaves the exception in the env; an app that rescues and
    # renders a 500 itself may still have reported it through Rails.error.
    def explain_server_error(env, txn)
      return if txn.error || txn.status.to_i < 500

      txn.error = env["action_dispatch.exception"] || txn.reported_error || ServerErrorResponse.new(txn.status.to_i)
    end

    # Rack apps that are not Rails controllers (mounted engines, Sinatra, 404s).
    def fallback_name(env, status)
      return "Rack/404" if status == 404
      "Rack/#{env['REQUEST_METHOD']}"
    end

    # Time between the load balancer accepting the request and Ruby picking it
    # up, from X-Request-Start ("t=<seconds|ms|us>" as set by nginx/Heroku).
    def queue_time(env, now)
      raw = env["HTTP_X_REQUEST_START"] || env["HTTP_X_QUEUE_START"]
      return 0.0 unless raw

      value = raw.to_s.delete_prefix("t=").to_f
      return 0.0 if value <= 0

      seconds = if value > 1e15 then value / 1e6
                elsif value > 1e12 then value / 1e3
                else value
                end
      queued = (now - seconds) * 1000.0
      queued.positive? && queued < 60_000 ? queued : 0.0
    end
  end
end
