require_relative "../test_helper"
require "json"
require "msgpack"
require "zlib"
require "stringio"

# Every error occurrence is sent as its own event. These tests read the
# documents the reporter would POST; they do not assume where in the document
# the events sit, only that each is a map with a 32-hex "id" and a "tx".
class ErrorEventsAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  PROTOCOL = File.expand_path("../../docs/PROTOCOL.md", __dir__)

  def setup
    super
    @reporter = RubyAPM::Reporter.new(RubyAPM.config, RubyAPM.aggregator)
    @bodies = []
    @accept = true
    bodies = @bodies
    test = self
    @reporter.define_singleton_method(:post) do |body|
      bodies << body
      test.accept?
    end
  end

  def accept? = @accept

  # Flushes and returns the events in the document that was sent.
  def sent_events
    before = @bodies.size
    @reporter.flush
    return [] if @bodies.size == before

    events_in(MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read))
  end

  def events_in(node, found = [])
    case node
    when Hash
      if node["id"].to_s.match?(/\A\h{32}\z/) && node.key?("tx")
        found << node
      else
        node.each_value { |v| events_in(v, found) }
      end
    when Array
      node.each { |v| events_in(v, found) }
    end
    found
  end

  def raised(message)
    raise OrderFailed, message
  rescue OrderFailed => e
    e
  end

  def failing_request(name, message)
    app = lambda do |_|
      RubyAPM.set_transaction_name(name)
      raise OrderFailed, message
    end
    assert_raises(OrderFailed) { run_request(app) }
  end

  def test_a_request_that_raises_sends_one_event
    started = Time.now.to_f
    failing_request("Orders#create", "card declined")
    events = sent_events

    assert_equal 1, events.size, "one occurrence, one event"
    event = events.first
    assert_match(/\A\h{32}\z/, event["id"])
    assert_equal "Orders#create", event["tx"]
    assert_equal false, event["handled"]
    refute_nil event["ts"]
    json = JSON.generate(event)
    assert_includes json, "ErrorEventsAcceptanceTest::OrderFailed"
    assert_includes json, "card declined"
    assert_includes json, File.basename(__FILE__), "the event carries its backtrace"
    assert_operator Time.now.to_f, :>=, started
  end

  def test_every_occurrence_is_its_own_event
    3.times { failing_request("Orders#create", "card declined") }
    events = sent_events

    assert_equal 3, events.size
    assert_equal 3, events.map { |e| e["id"] }.uniq.size
  end

  def test_capture_exception_inside_a_request_sends_a_handled_event
    run_request(lambda do |_|
      RubyAPM.set_transaction_name("Orders#update")
      e = raised("stock mismatch")
      RubyAPM.capture_exception(e)
      RubyAPM.capture_exception(e) # the same object is one occurrence
      [200, {}, []]
    end)
    events = sent_events

    assert_equal 1, events.size
    assert_equal true, events.first["handled"]
    assert_equal "Orders#update", events.first["tx"]
  end

  def test_an_exception_captured_and_then_raised_is_one_unhandled_event
    app = lambda do |_|
      RubyAPM.set_transaction_name("Orders#destroy")
      e = raised("gone")
      RubyAPM.capture_exception(e)
      raise e
    end
    assert_raises(OrderFailed) { run_request(app) }
    events = sent_events

    assert_equal 1, events.size
    assert_equal false, events.first["handled"]
  end

  def test_capture_exception_outside_any_transaction_sends_an_unattributed_event
    RubyAPM.capture_exception(raised("in a thread"))
    events = sent_events

    assert_equal 1, events.size
    assert_equal "Background/unattributed", events.first["tx"]
    assert_equal true, events.first["handled"]
  end

  def test_event_messages_are_redacted
    RubyAPM.config.error_message_filter = ->(m, _) { m.gsub(/\d{4}-\d{4}/, "[card]") }
    failing_request("Orders#create", "charge 4242-4242 failed")
    events = sent_events

    assert_equal 1, events.size
    json = JSON.generate(events.first)
    assert_includes json, "charge [card] failed"
    refute_includes json, "4242-4242"
  ensure
    RubyAPM.config.error_message_filter = nil
  end

  def test_events_are_sent_again_after_a_failed_post
    failing_request("Orders#create", "first")
    @accept = false
    first = sent_events
    assert_equal 1, first.size

    failing_request("Orders#create", "second")
    @accept = true
    retried = sent_events
    assert_equal 2, retried.size, "the undelivered event goes out with the new one"
    assert_includes retried, first.first, "re-sent unchanged, with the same id"

    failing_request("Orders#create", "third")
    later = sent_events
    assert_equal 1, later.size, "delivered events are not sent again"
  end

  def test_protocol_documents_every_event_field
    doc = File.read(PROTOCOL)
    section = doc[/^### Event\b.*?(?=^\#{1,3} |\z)/m]
    refute_nil section, "docs/PROTOCOL.md needs a '### Event' section"

    failing_request("Orders#create", "boom")
    run_request(lambda do |_|
      RubyAPM.set_transaction_name("Orders#update")
      RubyAPM.capture_exception(raised("handled"))
      [200, {}, []]
    end)
    RubyAPM.capture_exception(raised("outside"))
    fields = sent_events.flat_map(&:keys).uniq
    refute_empty fields, "no events were sent"

    missing = fields.reject { |f| section.include?("`#{f}`") || section.include?("\"#{f}\"") }
    assert_empty missing, "event fields missing from the '### Event' section"
  end
end
