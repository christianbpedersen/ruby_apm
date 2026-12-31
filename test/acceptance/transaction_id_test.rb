require_relative "../test_helper"
require "msgpack"
require "zlib"
require "stringio"

# Acceptance: every transaction has a transaction_id, sent on its trace and on
# each of its events. Unattributed events have none.
#
# The assertions read the document the reporter would POST.
class TransactionIdAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  ID = /\A\h{32}\z/

  def setup
    super
    @threshold_before = RubyAPM.config.trace_threshold
    RubyAPM.config.trace_threshold = 0 # every transaction is slow enough to trace
  end

  def teardown
    RubyAPM.config.trace_threshold = @threshold_before
  end

  def test_a_failed_request_sends_the_same_id_on_its_trace_and_its_event
    failing_request("Orders#create")
    doc = flushed_document

    trace = only(doc["traces"])
    event = only(events_of(doc))
    assert_match ID, trace["transaction_id"].to_s
    assert_equal trace["transaction_id"], event["transaction_id"]
  end

  def test_every_event_of_one_request_carries_that_requests_id
    app = lambda do |_|
      RubyAPM.set_transaction_name("Orders#create")
      RubyAPM.capture_exception(raised("stock mismatch"))
      RubyAPM.capture_exception(raised("coupon expired"))
      raise OrderFailed, "card declined"
    end
    assert_raises(OrderFailed) { run_request(app) }
    doc = flushed_document

    trace = only(doc["traces"])
    events = events_of(doc)
    assert_equal 3, events.size
    assert_match ID, trace["transaction_id"].to_s
    assert_equal [trace["transaction_id"]] * 3, events.map { |e| e["transaction_id"] }
  end

  def test_a_successful_request_has_an_id_on_its_trace
    run_request(lambda do |_|
      RubyAPM.set_transaction_name("Orders#index")
      [200, {}, []]
    end)

    assert_match ID, only(flushed_document["traces"])["transaction_id"].to_s
  end

  def test_a_job_sends_the_same_id_on_its_trace_and_its_event
    assert_raises(OrderFailed) { RubyAPM.in_transaction("ReceiptJob") { raise OrderFailed, "no receipt" } }
    doc = flushed_document

    trace = only(doc["traces"])
    assert_match ID, trace["transaction_id"].to_s
    assert_equal trace["transaction_id"], only(events_of(doc))["transaction_id"]
  end

  def test_a_5xx_without_an_exception_sends_the_same_id_on_its_trace_and_its_event
    run_request(lambda do |_|
      RubyAPM.set_transaction_name("Orders#create")
      [500, {}, []]
    end)
    doc = flushed_document

    trace = only(doc["traces"])
    assert_match ID, trace["transaction_id"].to_s
    assert_equal trace["transaction_id"], only(events_of(doc))["transaction_id"]
  end

  def test_an_event_has_its_transactions_id_even_when_no_trace_is_sent
    RubyAPM.config.trace_threshold = 60_000
    2.times do
      run_request(lambda do |_|
        RubyAPM.set_transaction_name("Orders#update")
        RubyAPM.capture_exception(raised("handled"))
        [200, {}, []]
      end)
    end
    doc = flushed_document

    assert_empty doc["traces"], "a fast request with only a handled error is not traced"
    ids = events_of(doc).map { |e| e["transaction_id"].to_s }
    assert_equal 2, ids.size
    ids.each { |id| assert_match ID, id }
    assert_equal 2, ids.uniq.size
  end

  def test_each_transaction_gets_its_own_id
    failing_request("Orders#create")
    failing_request("Refunds#create")
    doc = flushed_document

    ids = doc["traces"].to_h { |t| [t["tx"], t["transaction_id"].to_s] }
    assert_equal ["Orders#create", "Refunds#create"], ids.keys.sort
    ids.each_value { |id| assert_match ID, id }
    assert_equal 2, ids.values.uniq.size
    events_of(doc).each { |e| assert_equal ids.fetch(e["tx"]), e["transaction_id"] }
  end

  def test_an_unattributed_event_has_no_transaction_id
    failing_request("Orders#create")
    RubyAPM.capture_exception(raised("in a thread"))
    events = events_of(flushed_document).to_h { |e| [e["tx"], e] }

    assert_match ID, events.fetch("Orders#create")["transaction_id"].to_s
    assert_nil events.fetch("Background/unattributed")["transaction_id"]
  end

  private

  def raised(message)
    raise OrderFailed, message
  rescue OrderFailed => e
    e
  end

  def failing_request(name)
    app = lambda do |_|
      RubyAPM.set_transaction_name(name)
      raise OrderFailed, "card declined"
    end
    assert_raises(OrderFailed) { run_request(app) }
  end

  def flushed_document
    sent = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |body| sent = body; true }
    assert reporter.flush
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(sent)).read)
  ensure
    reporter.singleton_class.send(:remove_method, :post)
  end

  def events_of(doc) = doc["buckets"].flat_map { |b| b["events"] }

  def only(list)
    assert_equal 1, list.size
    list.first
  end
end
