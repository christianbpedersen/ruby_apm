require_relative "../test_helper"
require "json"
require "msgpack"
require "zlib"
require "stringio"
require "active_support"
require "active_support/error_reporter"
require "sidekiq"
require "sentry-ruby"
require "ruby_apm/error_subscriber"
require "ruby_apm/instrumentation/sidekiq"
require "ruby_apm/instrumentation/sentry"

# Every error event says which integration caught it, in "mechanism". These
# tests read the events in the documents the reporter would POST.
class ErrorMechanismAcceptanceTest < RubyAPMTest
  class Crash < StandardError; end

  class ImportJob
    def queue_name = "default"
  end

  MECHANISMS = ["rack", "sidekiq", "active_job", "rails.error", "sentry", "manual"].freeze

  def setup
    super
    ::Sentry.init { |c| c.dsn = nil } # nothing is sent anywhere
    RubyAPM::Instrumentation::Sentry.install!
    @reporter = RubyAPM::Reporter.new(RubyAPM.config, RubyAPM.aggregator)
    @bodies = []
    bodies = @bodies
    @reporter.define_singleton_method(:post) { |body| bodies << body; true }
    # The app's Rails.error, with the agent subscribed as the Railtie does it.
    @rails_error = ActiveSupport::ErrorReporter.new
    @rails_error.subscribe(RubyAPM::ErrorSubscriber.new)
  end

  # --- rack -----------------------------------------------------------------

  def test_an_exception_escaping_the_middleware_is_rack
    crashing_request { raise Crash, "boom" }

    assert_event "rack", handled: false
  end

  # Rails catches controller exceptions below the middleware and renders a 500.
  def test_a_controller_exception_rendered_by_rails_is_rack
    request do
      begin
        ActiveSupport::Notifications.instrument("process_action.action_controller",
                                                controller: "OrdersController", action: "create") { raise Crash, "in action" }
      rescue Crash
        [500, {}, []]
      end
    end

    assert_event "rack", handled: false
  end

  def test_an_exception_left_in_the_env_by_show_exceptions_is_rack
    request do |env|
      env["action_dispatch.exception"] = raised("routing")
      [500, {}, []]
    end

    assert_event "rack", handled: false
  end

  def test_a_5xx_without_an_exception_is_rack_with_class_http_500
    request { [500, {}, []] }

    event = assert_event "rack"
    assert_equal "HTTP 500", event["class"]
  end

  def test_other_5xx_statuses_without_an_exception_are_rack_too
    request { [503, {}, []] }

    event = assert_event "rack"
    assert_equal "HTTP 503", event["class"]
  end

  # --- sidekiq --------------------------------------------------------------

  def test_a_failing_sidekiq_job_is_sidekiq
    sidekiq_job { raise Crash, "job failed" }

    assert_event "sidekiq", handled: false
  end

  # --- active_job -----------------------------------------------------------

  def test_a_failing_active_job_is_active_job
    active_job { raise Crash, "job failed" }

    assert_event "active_job", handled: false
  end

  # --- rails.error ----------------------------------------------------------

  def test_a_rescued_5xx_reported_through_rails_error_is_rails_error
    request do
      @rails_error.report(raised("rescued and rendered"), handled: true)
      [500, {}, []]
    end

    event = assert_event "rails.error"
    assert_equal Crash.name, event["class"]
  end

  # Rails reports unhandled exceptions to Rails.error as well; that does not
  # change what caught them.
  def test_an_escaping_exception_also_reported_to_rails_error_stays_rack
    crashing_request do
      e = raised("boom")
      @rails_error.report(e, handled: false)
      raise e
    end

    assert_event "rack", handled: false
  end

  def test_a_job_exception_also_reported_to_rails_error_stays_with_the_job
    sidekiq_job do
      e = raised("sidekiq boom")
      @rails_error.report(e, handled: false)
      raise e
    end
    assert_event "sidekiq"

    active_job do
      e = raised("active job boom")
      @rails_error.report(e, handled: false)
      raise e
    end
    assert_event "active_job"
  end

  # --- sentry ---------------------------------------------------------------

  def test_sentry_capture_exception_in_a_request_is_sentry
    request do
      ::Sentry.capture_exception(raised("caught"))
      [200, {}, []]
    end

    assert_event "sentry", handled: true
  end

  def test_sentry_capture_exception_outside_any_transaction_is_sentry
    ::Sentry.capture_exception(raised("in a thread"))

    assert_event "sentry", handled: true
  end

  def test_an_exception_sent_to_sentry_and_then_raised_is_what_it_escaped_from
    crashing_request do
      e = raised("boom")
      ::Sentry.capture_exception(e)
      raise e
    end
    assert_event "rack", handled: false

    sidekiq_job do
      e = raised("sidekiq boom")
      ::Sentry.capture_exception(e)
      raise e
    end
    assert_event "sidekiq", handled: false

    active_job do
      e = raised("active job boom")
      ::Sentry.capture_exception(e)
      raise e
    end
    assert_event "active_job", handled: false
  end

  # --- manual ---------------------------------------------------------------

  def test_capture_exception_in_a_request_is_manual
    request do
      RubyAPM.capture_exception(raised("caught"))
      [200, {}, []]
    end

    assert_event "manual", handled: true
  end

  def test_capture_exception_in_a_job_is_manual
    sidekiq_job { RubyAPM.capture_exception(raised("caught")) }
    assert_event "manual", handled: true

    active_job { RubyAPM.capture_exception(raised("caught")) }
    assert_event "manual", handled: true
  end

  def test_capture_exception_outside_any_transaction_is_manual
    RubyAPM.capture_exception(raised("in a thread"))

    assert_event "manual", handled: true
  end

  def test_notice_error_is_manual
    request do
      RubyAPM.notice_error(raised("noticed"))
      [200, {}, []]
    end
    assert_event "manual"

    sidekiq_job { RubyAPM.notice_error(raised("noticed in sidekiq")) }
    assert_event "manual"

    active_job { RubyAPM.notice_error(raised("noticed in active job")) }
    assert_event "manual"
  end

  def test_an_exception_reported_by_hand_and_then_raised_is_rack
    crashing_request do
      e = raised("captured first")
      RubyAPM.capture_exception(e)
      raise e
    end
    assert_event "rack", handled: false

    crashing_request do
      e = raised("noticed first")
      RubyAPM.notice_error(e)
      raise e
    end
    assert_event "rack", handled: false
  end

  # --- together -------------------------------------------------------------

  def test_each_event_of_one_request_has_its_own_mechanism
    crashing_request do
      RubyAPM.capture_exception(raised("by hand"))
      ::Sentry.capture_exception(raised("to sentry"))
      raise Crash, "escaped"
    end

    by_message = sent_events.to_h { |e| [e["message"], e["mechanism"]] }
    assert_equal({ "by hand" => "manual", "to sentry" => "sentry", "escaped" => "rack" }, by_message)
  end

  def test_occurrences_of_one_group_keep_their_own_mechanism
    # One line raises every time, so class, message and first frame match.
    fail_it = -> { raise Crash, "same everywhere" }
    request do
      begin
        fail_it.call
      rescue Crash => e
        RubyAPM.capture_exception(e)
      end
      [200, {}, []]
    end
    crashing_request { fail_it.call }

    assert_equal ["manual", "rack"], sent_events.map { |e| e["mechanism"] }.sort
  end

  def test_an_event_from_in_transaction_has_a_mechanism_too
    assert_raises(Crash) { RubyAPM.in_transaction("Nightly") { raise Crash, "script" } }

    events = sent_events
    assert_equal 1, events.size
    assert_includes MECHANISMS, events.first["mechanism"]
  end

  private

  def raised(message)
    raise Crash, message
  rescue Crash => e
    e
  end

  def request
    run_request(lambda do |env|
      RubyAPM.set_transaction_name("Orders#create")
      yield env
    end)
  end

  def crashing_request
    assert_raises(Crash) { request { yield } }
  end

  # Runs the block as a native Sidekiq worker; a Crash propagates to Sidekiq.
  def sidekiq_job
    RubyAPM::Instrumentation::Sidekiq::ServerMiddleware.new.call(Object.new, { "class" => "HardWorker", "jid" => "1" }, "default") { yield }
  rescue Crash
    # Sidekiq would retry it
  end

  def active_job
    ActiveSupport::Notifications.instrument("perform.active_job", job: ImportJob.new) { yield }
  rescue Crash
    # the queue adapter would handle it
  end

  # Flushes and returns the events in the document that was sent.
  def sent_events
    before = @bodies.size
    @reporter.flush
    return [] if @bodies.size == before

    doc = MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read)
    doc["buckets"].flat_map { |b| b["events"] }
  end

  def assert_event(mechanism, handled: nil)
    events = sent_events
    assert_equal 1, events.size, "one occurrence, one event"
    event = events.first
    assert_equal mechanism, event["mechanism"], "mechanism of #{event['class']}: #{event['message']}"
    assert_equal handled, event["handled"] unless handled.nil?
    event
  end
end
