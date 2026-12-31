require_relative "../test_helper"
require "json"
require "logger"
require "msgpack"
require "zlib"
require "stringio"

# config.before_send sees every error event before it is sent, and decides what
# ships. These tests read the documents the reporter would POST.
class BeforeSendAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  WIRE_KEYS = %w[id ts tx_type tx class message backtrace handled uri].freeze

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

    @log = StringIO.new
    @previous_logger = RubyAPM.config.logger
    logger = Logger.new(@log)
    logger.formatter = proc { |severity, _, _, message| "#{severity} #{message.to_s.tr("\n", ' ')}\n" }
    RubyAPM.config.logger = logger
    @calls = []
  end

  def teardown
    RubyAPM.config.before_send = nil if RubyAPM.config.respond_to?(:before_send=)
    RubyAPM.config.logger = @previous_logger
    super
  end

  def accept? = @accept

  def warnings = @log.string.lines.grep(/\AWARN /)

  # Installs a before_send that records its arguments, then returns what the
  # block returns (the event itself without a block).
  def before_send(&block)
    calls = @calls
    RubyAPM.config.before_send = lambda do |event, exception|
      calls << [Marshal.load(Marshal.dump(event)), exception]
      block ? block.call(event, exception) : event
    end
  end

  # Flushes and returns the document that was sent.
  def sent_document
    before = @bodies.size
    @reporter.flush
    return {} if @bodies.size == before

    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read)
  end

  def events_of(doc) = Array(doc["buckets"]).flat_map { |b| Array(b["events"]) }

  def error_rows_of(doc) = Array(doc["buckets"]).flat_map { |b| Array(b["errors"]) }

  def sent_events = events_of(sent_document)

  def occurrences(doc) = error_rows_of(doc).sum { |row| row["count"] }

  def raised(message)
    raise OrderFailed, message
  rescue OrderFailed => e
    e
  end

  def request(name, path = "/orders")
    run_request(lambda do |_|
      RubyAPM.set_transaction_name(name)
      yield
      [200, {}, []]
    end, path)
  end

  def failing_request(message = "card declined", name: "Orders#create", error: nil)
    error ||= OrderFailed.new(message)
    assert_raises(OrderFailed) { request(name) { raise error } }
    error
  end

  # --- called once per event -------------------------------------------------

  def test_it_is_called_with_the_event_in_wire_format_and_the_real_exception
    before_send
    error = failing_request
    events = sent_events

    assert_equal 1, @calls.size
    event, exception = @calls.first
    assert_same error, exception
    assert_empty WIRE_KEYS - event.keys, "the Hash uses the wire format's string keys"
    assert(event.keys.all?(String), "keys: #{event.keys.inspect}")
    assert_equal "web", event["tx_type"]
    assert_equal "Orders#create", event["tx"]
    assert_equal "BeforeSendAcceptanceTest::OrderFailed", event["class"]
    assert_equal "card declined", event["message"]
    assert_equal false, event["handled"]
    assert_equal "/orders", event["uri"]
    assert_equal [event], events, "an event returned as it came ships as it came"
  end

  def test_it_is_called_once_for_every_occurrence
    before_send
    errors = Array.new(3) { failing_request }
    sent_events

    assert_equal 3, @calls.size
    assert_equal 3, @calls.map { |event, _| event["id"] }.uniq.size
    errors.zip(@calls).each { |error, (_, exception)| assert_same error, exception }
  end

  def test_an_exception_captured_twice_and_then_raised_is_one_call
    before_send
    error = raised("gone")
    assert_raises(OrderFailed) do
      request("Orders#destroy") do
        RubyAPM.capture_exception(error)
        RubyAPM.capture_exception(error)
        raise error
      end
    end
    sent_events

    assert_equal 1, @calls.size
    assert_same error, @calls.first.last
  end

  def test_it_is_called_for_handled_exceptions_inside_and_outside_transactions
    before_send
    inside = raised("inside")
    outside = raised("outside")
    request("Orders#update") { RubyAPM.capture_exception(inside) }
    RubyAPM.capture_exception(outside)
    sent_events

    assert_equal 2, @calls.size
    by_tx = @calls.to_h { |event, exception| [event["tx"], [event["handled"], exception]] }
    assert_equal [true, inside], by_tx["Orders#update"]
    assert_equal [true, outside], by_tx["Background/unattributed"]
    assert_same inside, by_tx["Orders#update"].last
    assert_same outside, by_tx["Background/unattributed"].last
  end

  def test_it_is_not_called_again_when_a_failed_post_is_retried
    before_send { |event, _| event.merge("message" => "#{event['message']}!") }
    failing_request
    @accept = false
    first = sent_events
    @accept = true
    retried = sent_events

    assert_equal 1, @calls.size
    assert_equal ["card declined!"], first.map { |e| e["message"] }
    assert_equal first, retried
  end

  # --- what it returns is what ships ----------------------------------------

  def test_the_returned_hash_is_what_ships
    returned = nil
    before_send do |event, exception|
      returned = event.merge("message" => "changed for #{exception.class.name}", "backtrace" => ["app/scrubbed.rb:1"],
                             "tenant" => "acme")
      returned.delete("uri")
      returned
    end
    failing_request

    assert_equal [returned], sent_events
  end

  def test_changes_made_in_place_ship_when_the_event_is_returned
    before_send do |event, _|
      event["message"] = "changed in place"
      event
    end
    failing_request

    assert_equal ["changed in place"], sent_events.map { |e| e["message"] }
  end

  def test_scrubbed_text_is_nowhere_in_the_document
    before_send do |event, _|
      event.merge("message" => event["message"].gsub("hunter2", "[scrubbed]"),
                  "backtrace" => event["backtrace"].map { |line| line.gsub("hunter2", "[scrubbed]") })
    end
    error = OrderFailed.new("password hunter2 rejected")
    error.set_backtrace(["app/users/hunter2/login.rb:3"])
    failing_request(error: error)
    doc = sent_document

    assert_equal ["password [scrubbed] rejected"], events_of(doc).map { |e| e["message"] }
    refute_includes JSON.generate(doc), "hunter2", "the errors row must not carry what before_send removed"
    assert_equal 1, occurrences(doc)
    assert_equal ["password [scrubbed] rejected"], error_rows_of(doc).map { |r| r["message"] },
                 "the errors row matches its event, so the server files them together"
  end

  # --- nil drops the event --------------------------------------------------

  def test_nil_drops_the_event_but_the_occurrence_is_still_counted
    before_send { |_, _| nil }
    3.times { failing_request }
    doc = sent_document

    assert_equal 3, @calls.size
    assert_empty events_of(doc)
    assert_equal 3, occurrences(doc)
  end

  def test_only_the_events_it_returns_nil_for_are_dropped
    before_send { |event, exception| exception.message == "noise" ? nil : event }
    failing_request("noise")
    failing_request("real")
    failing_request("noise")
    doc = sent_document

    assert_equal ["real"], events_of(doc).map { |e| e["message"] }
    assert_equal 3, occurrences(doc)
  end

  def test_nil_drops_an_event_from_outside_any_transaction
    before_send { |_, _| nil }
    RubyAPM.capture_exception(raised("in a thread"))
    doc = sent_document

    assert_equal 1, @calls.size
    assert_empty events_of(doc)
    assert_equal 1, occurrences(doc)
  end

  # --- if it raises ---------------------------------------------------------

  def test_if_it_raises_the_event_ships_unchanged_and_one_warning_is_logged
    before_send { |_, _| raise "broken hook" }
    failing_request
    doc = sent_document

    assert_equal 1, @calls.size
    assert_equal [@calls.first.first], events_of(doc)
    assert_equal 1, occurrences(doc)
    assert_equal 1, warnings.size, "log: #{@log.string}"
    assert_match(/before_send|broken hook/, warnings.first)
  end

  def test_half_made_changes_do_not_ship_when_it_raises
    before_send do |event, _|
      event["message"].replace("half done") unless event["message"].frozen?
      event["backtrace"].clear
      event.delete("uri")
      raise "broken hook"
    end
    failing_request
    doc = sent_document

    assert_equal 1, @calls.size
    assert_equal [@calls.first.first], events_of(doc)
    assert_equal ["card declined"], error_rows_of(doc).map { |r| r["message"] }
    refute_empty error_rows_of(doc).first["backtrace"]
  end

  def test_an_error_in_the_hook_outside_a_transaction_does_not_reach_the_app
    before_send { |_, _| raise "broken hook" }
    RubyAPM.capture_exception(raised("in a thread"))
    events = sent_events

    assert_equal ["in a thread"], events.map { |e| e["message"] }
    assert_equal 1, warnings.size, "log: #{@log.string}"
  end
end
