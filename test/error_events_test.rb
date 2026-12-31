require_relative "test_helper"

class ErrorEventsTest < RubyAPMTest
  def test_events_are_capped_while_every_occurrence_is_still_counted
    25.times { |i| RubyAPM.capture_exception(RuntimeError.new("order #{i} failed")) }
    bucket, = drained

    # Messages differing only in numbers are one group, as on the server.
    assert_equal RubyAPM::Aggregator::MAX_EVENTS_PER_GROUP, bucket.events.size
    assert_equal 25, bucket.errors.values.sum { |e| e["count"] }
  end

  def test_events_before_send_drops_take_no_room_under_the_caps
    RubyAPM.config.before_send = ->(event, _) { event["message"].end_with?("keep") ? event : nil }
    25.times { RubyAPM.capture_exception(RuntimeError.new("noise")) }
    25.times { |i| RubyAPM.capture_exception(RuntimeError.new("order #{i} keep")) }
    bucket, = drained

    assert_equal RubyAPM::Aggregator::MAX_EVENTS_PER_GROUP, bucket.events.size
    assert_equal 50, bucket.errors.values.sum { |e| e["count"] }
  ensure
    RubyAPM.config.before_send = nil
  end

  def test_a_message_before_send_removes_or_retypes_does_not_break_the_flush
    reporter = RubyAPM::Reporter.new(RubyAPM.config, RubyAPM.aggregator)
    sent = []
    reporter.define_singleton_method(:post) { |body| sent << body }
    [->(e, _) { e.except("message") }, ->(e, _) { e.merge("message" => 42) }].each do |hook|
      RubyAPM.config.before_send = hook
      RubyAPM.capture_exception(RuntimeError.new("secret"))

      assert reporter.flush, reporter.stats[:last_error]
    end
    assert_equal 2, sent.size
  ensure
    RubyAPM.config.before_send = nil
  end

  def test_event_strings_are_valid_utf8_without_nul
    error = RuntimeError.new("bad \xFF\u0000 byte".b)
    error.set_backtrace(["app/\xFF.rb:1".b])
    RubyAPM.capture_exception(error)
    event = drained.first.events.first

    [event["message"], event["backtrace"].first].each do |s|
      assert_equal Encoding::UTF_8, s.encoding
      assert s.valid_encoding?
      refute_includes s, "\u0000"
    end
  end
end
