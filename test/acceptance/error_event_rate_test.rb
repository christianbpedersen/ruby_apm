require_relative "../test_helper"
require "msgpack"
require "zlib"
require "stringio"

# config.error_sample_rate keeps that fraction of error events, while the errors
# rows keep counting every occurrence. These tests read the documents the
# reporter would POST.
class ErrorEventRateAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  SEED = 12_345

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

  def teardown
    RubyAPM.config.error_sample_rate = 1.0 if RubyAPM.config.respond_to?(:error_sample_rate=)
  end

  def accept? = @accept

  # Flushes and returns the document that was sent.
  def sent_document
    before = @bodies.size
    @reporter.flush
    assert_operator @bodies.size, :>, before, "the agent sent nothing"
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read)
  end

  def events(doc) = doc["buckets"].flat_map { |b| b["events"] || [] }
  def error_rows(doc) = doc["buckets"].flat_map { |b| b["errors"] || [] }
  def counted(doc) = error_rows(doc).sum { |r| r["count"] }

  def occur(times, message = "card declined")
    times.times { RubyAPM.capture_exception(OrderFailed.new(message)) }
  end

  # 1,000 occurrences in flushes of 10, so that the per-flush and per-group caps
  # never drop an event. Returns [events shipped, occurrences counted].
  def thousand_occurrences
    previous = srand(SEED)
    shipped = []
    count = 0
    100.times do
      occur(10)
      doc = sent_document
      shipped.concat(events(doc))
      count += counted(doc)
    end
    [shipped, count]
  ensure
    srand(previous) if previous
  end

  def test_error_sample_rate_defaults_to_1
    assert_equal 1.0, RubyAPM::Config.new.error_sample_rate
  end

  def test_the_default_rate_ships_every_event_marked_with_rate_1
    shipped, count = thousand_occurrences

    assert_equal 1_000, shipped.size
    assert_equal 1_000, count
    assert_equal [1.0], shipped.map { |e| e["sample_rate"] }.uniq
  end

  def test_a_rate_of_half_ships_about_half_of_1000_events_and_counts_them_all
    RubyAPM.config.error_sample_rate = 0.5
    shipped, count = thousand_occurrences

    # Six standard deviations either side of 500, whatever the random source.
    assert_includes 400..600, shipped.size
    assert_equal 1_000, count
    assert_equal [0.5], shipped.map { |e| e["sample_rate"] }.uniq
  end

  def test_a_rate_of_zero_ships_no_events_and_counts_every_occurrence
    RubyAPM.config.error_sample_rate = 0.0

    app = lambda do |_|
      RubyAPM.set_transaction_name("Orders#create")
      RubyAPM.capture_exception(OrderFailed.new("handled"))
      raise OrderFailed, "unhandled"
    end
    20.times { assert_raises(OrderFailed) { run_request(app) } }
    occur(20, "outside any transaction")
    doc = sent_document

    assert_empty events(doc)
    assert_equal({ "handled" => 20, "unhandled" => 20, "outside any transaction" => 20 },
                 error_rows(doc).group_by { |r| r["message"] }.transform_values { |rows| rows.sum { |r| r["count"] } })
    assert_equal 20, doc["buckets"].flat_map { |b| b["transactions"] }.sum { |t| t["errors"] }
  end

  def test_an_event_sent_again_keeps_the_rate_it_was_sampled_at
    occur(1)
    @accept = false
    first = events(sent_document)
    assert_equal [1.0], first.map { |e| e["sample_rate"] }

    RubyAPM.config.error_sample_rate = 0.0
    @accept = true
    retried = events(sent_document)

    assert_equal first, retried
  end

  def test_the_ends_of_the_range_are_accepted
    [0.0, 1.0, 0, 1, 0.25].each do |rate|
      RubyAPM.configure { |c| c.error_sample_rate = rate }

      assert_equal rate, RubyAPM.config.error_sample_rate
    end
  end

  def test_a_rate_outside_0_to_1_raises_argument_error
    config = RubyAPM::Config.new
    assert_respond_to config, :error_sample_rate=

    [-0.1, 1.1, -1, 2, 100].each do |rate|
      assert_raises(ArgumentError, "#{rate} was accepted") { config.error_sample_rate = rate }
    end
    assert_equal 1.0, config.error_sample_rate, "a rejected rate changes nothing"
  end
end
