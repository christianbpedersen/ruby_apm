module RubyAPM
  module Instrumentation
    # Records the same exceptions the app reports to Sentry. Every capture
    # path in sentry-ruby/sentry-rails (unhandled request errors, ActiveJob and
    # Sidekiq failures, the Rails error reporter, explicit
    # Sentry.capture_exception calls) goes through Sentry::Hub#capture_exception,
    # so that is where this hooks in, applying Sentry's excluded_exceptions.
    module Sentry
      module HubCapture
        def capture_exception(exception, **options, &block)
          Instrumentation::Sentry.notice(exception)
          super
        end
      end

      module_function

      def install!
        return if ::Sentry::Hub.ancestors.include?(HubCapture)

        ::Sentry::Hub.prepend(HubCapture)
      end

      def notice(exception)
        return unless exception.is_a?(Exception)
        return unless sentry_would_capture?(exception)

        RubyAPM.capture_handled(exception, "sentry")
      rescue StandardError => e
        Subscribers.warn(e)
      end

      def sentry_would_capture?(exception)
        config = ::Sentry.configuration if ::Sentry.respond_to?(:initialized?) && ::Sentry.initialized?
        return true unless config.respond_to?(:exception_class_allowed?)

        config.exception_class_allowed?(exception)
      end
    end
  end
end
