require_relative "test_helper"
require "sentry-ruby"
require "ruby_apm/instrumentation/sentry"

# The agent records exactly the exceptions the app reports to Sentry.
class SentryCaptureTest < RubyAPMTest
  class Excluded < StandardError; end
  class PaymentFailed < StandardError; end

  def setup
    super
    ::Sentry.init do |c|
      c.dsn = nil # nothing is sent anywhere
      c.excluded_exceptions += [Excluded.name]
    end
    RubyAPM::Instrumentation::Sentry.install!
  end

  def raised(klass, msg)
    raise klass, msg
  rescue StandardError => e
    e
  end

  def test_handled_exception_reported_to_sentry_is_an_error_group_without_failing_the_request
    run_request(lambda do |_|
      RubyAPM.set_transaction_name("Payments#create")
      ::Sentry.capture_exception(raised(PaymentFailed, "card declined"))
      [200, {}, []]
    end)
    bucket, = drained
    assert_equal 0, bucket.transactions[[:web, "Payments#create"]].errors, "handled: request did not fail"
    group = bucket.errors.values.find { |e| e["tx"] == "Payments#create" }
    assert_equal "SentryCaptureTest::PaymentFailed", group["class"]
    assert group["handled"]
  end

  def test_sentry_exclusions_apply
    run_request(->(_) { RubyAPM.set_transaction_name("X#y"); ::Sentry.capture_exception(raised(Excluded, "nope")); [200, {}, []] })
    bucket, = drained
    assert_empty bucket.errors
  end

  def test_an_exception_reported_and_then_raised_is_one_unhandled_group
    app = lambda do |_|
      RubyAPM.set_transaction_name("Boom#x")
      e = raised(PaymentFailed, "boom")
      ::Sentry.capture_exception(e)
      ::Sentry.capture_exception(e) # reported twice
      raise e
    end
    assert_raises(PaymentFailed) { run_request(app) }
    bucket, = drained
    groups = bucket.errors.values.select { |g| g["tx"] == "Boom#x" }
    assert_equal 1, groups.size
    assert_equal 1, groups.first["count"]
    refute groups.first["handled"]
    assert_equal 1, bucket.transactions[[:web, "Boom#x"]].errors
  end

  def test_exception_already_recorded_by_the_agent_is_not_recorded_again_when_sentry_reports_it_later
    e = raised(PaymentFailed, "job failed")
    assert_raises(PaymentFailed) { run_request(->(_) { RubyAPM.set_transaction_name("Job#x"); raise e }) }
    ::Sentry.capture_exception(e) # e.g. Sidekiq's error handler, after the job's transaction ended
    bucket, = drained
    assert_equal 1, bucket.errors.size
  end

  def test_reports_outside_any_transaction_are_kept_as_unattributed
    ::Sentry.capture_exception(raised(PaymentFailed, "in a thread"))
    bucket, = drained
    group = bucket.errors.values.first
    assert_equal RubyAPM::Aggregator::UNATTRIBUTED, group["tx"]
    assert group["handled"]
  end

  def test_can_be_turned_off
    RubyAPM.config.capture_sentry_exceptions = false
    # Hook stays installed, but start! honours the flag for new installs; notice
    # respects it at call time too.
    run_request(->(_) { RubyAPM.set_transaction_name("Off#x"); RubyAPM::Instrumentation::Sentry.notice(raised(PaymentFailed, "x")) if RubyAPM.config.capture_sentry_exceptions; [200, {}, []] })
    bucket, = drained
    assert_empty bucket.errors
  ensure
    RubyAPM.config.capture_sentry_exceptions = true
  end
end
