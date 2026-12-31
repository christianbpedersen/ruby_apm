require_relative "test_helper"

class ErrorEventsTest < RubyAPMTest
  def test_events_are_capped_while_every_occurrence_is_still_counted
    extra = 3
    (RubyAPM::Aggregator::MAX_EVENTS_PER_BUCKET + extra).times { RubyAPM.capture_exception(RuntimeError.new("storm")) }
    bucket, = drained

    assert_equal RubyAPM::Aggregator::MAX_EVENTS_PER_BUCKET, bucket.events.size
    assert_equal RubyAPM::Aggregator::MAX_EVENTS_PER_BUCKET + extra, bucket.errors.values.sum { |e| e["count"] }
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
