require_relative "../test_helper"
require "msgpack"
require "zlib"
require "stringio"

# The agent caps the events it ships per flush, in total and per error group,
# while the errors rows keep counting every occurrence. These tests read the
# documents the reporter would POST.
class ErrorEventCapsAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  PER_GROUP = 10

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
    RubyAPM.config.max_error_events_per_flush = 100 if RubyAPM.config.respond_to?(:max_error_events_per_flush=)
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

  # { message => occurrences counted in the errors rows }
  def counted(doc)
    error_rows(doc).group_by { |r| r["message"] }.transform_values { |rows| rows.sum { |r| r["count"] } }
  end

  def shipped(doc) = events(doc).map { |e| e["message"] }.tally

  # One error group per message: same class, transaction and raise site. The
  # names differ in letters, since messages differing only in digits are one group.
  def group_names(n) = ("aa".."zz").first(n).map { |s| "kind #{s}" }

  def occur(message, times)
    times.times { RubyAPM.capture_exception(OrderFailed.new(message)) }
  end

  # Runs the block with the wall clock reading +time+.
  def as_of(time)
    real = Time.method(:now)
    Time.singleton_class.send(:define_method, :now) { time }
    yield
  ensure
    Time.singleton_class.send(:define_method, :now, real)
  end

  def test_max_error_events_per_flush_defaults_to_100
    assert_equal 100, RubyAPM::Config.new.max_error_events_per_flush
  end

  def test_a_noisy_error_ships_10_events_and_counts_every_occurrence
    occur("storm", 1_000)
    doc = sent_document

    assert_equal PER_GROUP, events(doc).size
    assert_equal PER_GROUP, events(doc).map { |e| e["id"] }.uniq.size
    assert_equal({ "storm" => 1_000 }, counted(doc))
  end

  def test_a_noisy_error_raised_by_requests_is_capped_the_same_way
    app = lambda do |_|
      RubyAPM.set_transaction_name("Orders#create")
      raise OrderFailed, "card declined"
    end
    50.times { assert_raises(OrderFailed) { run_request(app) } }
    doc = sent_document

    assert_equal PER_GROUP, events(doc).size
    assert_equal({ "card declined" => 50 }, counted(doc))
    assert_equal 50, doc["buckets"].flat_map { |b| b["transactions"] }.sum { |t| t["errors"] }
  end

  def test_a_flush_ships_at_most_100_events_and_at_most_10_per_group
    names = group_names(30)
    names.each { |name| occur(name, 20) }
    doc = sent_document

    assert_equal 100, events(doc).size
    assert_operator shipped(doc).values.max, :<=, PER_GROUP
    assert_equal names.to_h { |n| [n, 20] }, counted(doc), "capped occurrences still count, in every group"
  end

  def test_a_noisy_group_does_not_use_up_the_flush_cap
    occur("storm", 500)
    occur("rare", 1)
    doc = sent_document

    assert_equal({ "storm" => PER_GROUP, "rare" => 1 }, shipped(doc))
    assert_equal({ "storm" => 500, "rare" => 1 }, counted(doc))
  end

  def test_max_error_events_per_flush_can_be_lowered
    RubyAPM.config.max_error_events_per_flush = 25
    names = group_names(5)
    names.each { |name| occur(name, 20) }
    doc = sent_document

    assert_equal 25, events(doc).size
    assert_operator shipped(doc).values.max, :<=, PER_GROUP
    assert_equal names.to_h { |n| [n, 20] }, counted(doc)
  end

  def test_max_error_events_per_flush_can_be_raised
    RubyAPM.config.max_error_events_per_flush = 150
    group_names(20).each { |name| occur(name, 20) }
    doc = sent_document

    assert_equal 150, events(doc).size
    assert_operator shipped(doc).values.max, :<=, PER_GROUP
  end

  def test_a_max_below_the_per_group_cap_applies_to_a_single_group
    RubyAPM.config.max_error_events_per_flush = 3
    occur("storm", 20)
    doc = sent_document

    assert_equal 3, events(doc).size
    assert_equal({ "storm" => 20 }, counted(doc))
  end

  def test_the_caps_start_over_at_each_flush
    2.times do
      occur("storm", 40)
      doc = sent_document

      assert_equal PER_GROUP, events(doc).size
      assert_equal({ "storm" => 40 }, counted(doc))
    end
  end

  # A flush can carry more than one minute; the caps are for the whole flush.
  def test_the_caps_cover_all_the_minutes_in_one_flush
    names = group_names(15)
    as_of(Time.now - 120) { names.each { |name| occur(name, 8) } }
    names.each { |name| occur(name, 8) }
    doc = sent_document

    assert_equal 2, doc["buckets"].size, "the occurrences are in two different minutes"
    assert_operator events(doc).size, :<=, 100
    assert_operator shipped(doc).values.max, :<=, PER_GROUP
    assert_equal 15 * 8 * 2, counted(doc).values.sum
  end

  def test_the_caps_hold_when_an_undelivered_flush_is_sent_again
    names = group_names(15)
    @accept = false
    names.each { |name| occur(name, 20) }
    sent_document
    names.each { |name| occur(name, 20) }
    @accept = true
    doc = sent_document

    assert_operator events(doc).size, :<=, 100
    assert_operator shipped(doc).values.max, :<=, PER_GROUP
    assert_equal names.to_h { |n| [n, 40] }, counted(doc), "no occurrence is lost from the counts"
  end
end
