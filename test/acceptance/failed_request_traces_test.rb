require_relative "../test_helper"
require "msgpack"
require "zlib"
require "stringio"

# Acceptance: a failed request keeps its trace even when slower requests
# succeed in the same flush.
#
# Requests go through the middleware and the assertions read the document the
# reporter would POST. RubyAPM.clock is faked so durations are exact.
class FailedRequestTracesAcceptanceTest < RubyAPMTest
  class PaymentDeclined < StandardError; end
  class StockMissing < StandardError; end
  ERROR_CLASSES = Array.new(10) { |i| const_set("Failure#{i}", Class.new(StandardError)) }

  README = File.expand_path("../../README.md", __dir__)

  def setup
    super
    @limit_before = RubyAPM.config.max_traces_per_flush
    @now = RubyAPM.clock
    @original_clock = RubyAPM.method(:clock)
    test = self
    replace_clock(-> { test.now })
  end

  def teardown
    replace_clock(@original_clock)
    RubyAPM.config.max_traces_per_flush = @limit_before
  end

  attr_reader :now

  # --- a failure and a success of the same transaction ---------------------

  def test_fast_failure_followed_by_a_slower_success_keeps_both_traces
    failing("OrdersController#create", 30, PaymentDeclined)
    succeeding("OrdersController#create", 900)

    assert_failed_and_successful(flushed_traces)
  end

  def test_slow_success_followed_by_a_fast_failure_keeps_both_traces
    succeeding("OrdersController#create", 900)
    failing("OrdersController#create", 30, PaymentDeclined)

    assert_failed_and_successful(flushed_traces)
  end

  def test_the_failed_requests_trace_shows_its_own_sql_and_external_calls
    failing("OrdersController#create", 30, PaymentDeclined) do
      Widget.where(name: "declined").to_a
      RubyAPM.trace("External/pay.example.com/POST", category: :external) { advance(5) }
    end
    succeeding("OrdersController#create", 900) { RubyAPM.trace("Custom/successful work") { advance(1) } }

    failed = flushed_traces.find { |t| t["error"] }
    assert failed, "the failed request has a trace"
    names = node_names(failed["tree"])
    assert_includes names, "External/pay.example.com/POST"
    refute_includes names, "Custom/successful work"
    assert_match(/SELECT .*widgets/i, failed["tree"].to_s, "the failed request's SQL is in its trace")
    assert_in_delta 35.0, failed["duration"], 1.0
  end

  def test_a_fast_5xx_without_an_exception_is_a_failed_request
    responding("OrdersController#create", 30, 500)
    succeeding("OrdersController#create", 900)
    traces = flushed_traces

    assert_equal [["HTTP 500", 500], [nil, 200]].sort_by(&:to_s),
                 traces.map { |t| [t["error"], t["status"]] }.sort_by(&:to_s)
  end

  # --- failures against slower successes of other transactions -------------

  def test_fast_failure_survives_a_full_flush_of_slower_successes_recorded_after_it
    failing("A#fast_error", 30, PaymentDeclined)
    RubyAPM.config.max_traces_per_flush.times { |i| succeeding("Slow#{i}#show", 900) }

    assert_failure_survives(flushed_traces, "A#fast_error", "PaymentDeclined")
  end

  def test_fast_failure_survives_a_full_flush_of_slower_successes_recorded_before_it
    RubyAPM.config.max_traces_per_flush.times { |i| succeeding("Slow#{i}#show", 900) }
    failing("A#fast_error", 30, PaymentDeclined)

    assert_failure_survives(flushed_traces, "A#fast_error", "PaymentDeclined")
  end

  def test_fast_5xx_survives_a_full_flush_of_slower_successes
    responding("A#fast_error", 30, 503)
    RubyAPM.config.max_traces_per_flush.times { |i| succeeding("Slow#{i}#show", 900) }
    traces = flushed_traces

    assert_operator traces.size, :<=, RubyAPM.config.max_traces_per_flush
    assert traces.any? { |t| t["tx"] == "A#fast_error" && t["error"] == "HTTP 503" },
           "the 503 has a trace: #{summary(traces)}"
  end

  # --- different error classes ---------------------------------------------

  def test_two_error_classes_of_one_transaction_each_have_a_trace
    failing("OrdersController#create", 200, PaymentDeclined)
    failing("OrdersController#create", 30, StockMissing)

    assert_both_error_classes(flushed_traces)
  end

  def test_two_error_classes_each_have_a_trace_beside_a_slower_success
    failing("OrdersController#create", 30, StockMissing)
    succeeding("OrdersController#create", 900)
    failing("OrdersController#create", 200, PaymentDeclined)
    traces = flushed_traces

    assert_both_error_classes(traces)
    assert traces.any? { |t| t["error"].nil? }, "the successful request has a trace too: #{summary(traces)}"
  end

  # --- the per-flush limit -------------------------------------------------

  def test_successes_keep_half_the_slots_when_slower_failures_are_recorded_first
    30.times { |i| failing("Failing#{i}#show", 900, PaymentDeclined) }
    30.times { |i| succeeding("Slow#{i}#show", 400) }

    assert_shared_slots(flushed_traces, 20)
  end

  def test_successes_keep_half_the_slots_when_slower_failures_are_recorded_last
    30.times { |i| succeeding("Slow#{i}#show", 400) }
    30.times { |i| failing("Failing#{i}#show", 900, PaymentDeclined) }

    assert_shared_slots(flushed_traces, 20)
  end

  def test_both_keep_slots_when_faster_failures_are_interleaved_with_successes
    30.times do |i|
      failing("Orders#{i}#create", 30, PaymentDeclined)
      succeeding("Orders#{i}#create", 900)
    end

    assert_shared_slots(flushed_traces, 20)
  end

  def test_an_odd_configured_limit_is_respected_and_successes_get_at_least_half
    RubyAPM.config.max_traces_per_flush = 5
    12.times { |i| failing("Failing#{i}#show", 900, PaymentDeclined) }
    12.times { |i| succeeding("Slow#{i}#show", 400) }

    assert_shared_slots(flushed_traces, 5)
  end

  def test_many_error_classes_of_one_transaction_stay_within_the_limit
    RubyAPM.config.max_traces_per_flush = 3
    ERROR_CLASSES.each { |klass| failing("OrdersController#create", 30, klass) }
    traces = flushed_traces

    assert_operator traces.size, :<=, 3, summary(traces)
    assert_operator traces.map { |t| t["error"] }.uniq.size, :>=, 2,
                    "different error classes have their own traces: #{summary(traces)}"
  end

  # --- documentation -------------------------------------------------------

  def test_readme_describes_the_new_selection_rule
    row = File.readlines(README).find { |line| line.start_with?("| `max_traces_per_flush`") }
    assert row, "README has a max_traces_per_flush row"
    description = row.split("|")[3].to_s

    assert_match(/error|fail/i, description, "says how failed requests are selected")
    assert_match(/success|half/i, description, "says how slots are shared with successful requests")
  end

  private

  def replace_clock(callable)
    verbose, $VERBOSE = $VERBOSE, nil
    RubyAPM.define_singleton_method(:clock, &callable)
  ensure
    $VERBOSE = verbose
  end

  def advance(ms)
    @now += ms
  end

  def request(name, ms, status: 200, error: nil)
    app = lambda do |_env|
      RubyAPM.set_transaction_name(name)
      yield if block_given?
      advance(ms)
      raise error, "boom" if error
      [status, {}, []]
    end
    run_request(app)
  end

  def succeeding(name, ms, &work)
    request(name, ms, &work)
  end

  def failing(name, ms, error, &work)
    assert_raises(error) { request(name, ms, error: error, &work) }
  end

  # A 5xx the app rendered itself: nothing is raised.
  def responding(name, ms, status)
    request(name, ms, status: status)
  end

  # The traces in what the agent would POST.
  def flushed_traces
    sent = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |body| sent = body; true }
    assert reporter.flush
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(sent)).read)["traces"]
  ensure
    reporter.singleton_class.send(:remove_method, :post)
  end

  # A tree node is [name, category, start, duration, children, attrs?].
  def node_names(node)
    [node[0], *node[4].flat_map { |child| node_names(child) }]
  end

  def summary(traces)
    traces.map { |t| [t["tx"], t["error"], t["duration"]] }.inspect
  end

  def assert_failed_and_successful(traces)
    assert_equal 2, traces.size, summary(traces)
    failed, successful = traces.partition { |t| t["error"] }
    assert_equal [PaymentDeclined.name], failed.map { |t| t["error"] }, summary(traces)
    assert_in_delta 30.0, failed.first["duration"], 0.01
    assert_in_delta 900.0, successful.first["duration"], 0.01
    assert_equal ["OrdersController#create"] * 2, traces.map { |t| t["tx"] }
  end

  def assert_failure_survives(traces, name, error_name)
    assert_operator traces.size, :<=, RubyAPM.config.max_traces_per_flush, summary(traces)
    assert traces.any? { |t| t["tx"] == name && t["error"].to_s.end_with?(error_name) },
           "the failed request has a trace: #{summary(traces)}"
  end

  def assert_both_error_classes(traces)
    errors = traces.filter_map { |t| t["error"] }
    assert_includes errors, PaymentDeclined.name, summary(traces)
    assert_includes errors, StockMissing.name, summary(traces)
  end

  def assert_shared_slots(traces, limit)
    failed, successful = traces.partition { |t| t["error"] }
    assert_operator traces.size, :<=, limit, summary(traces)
    assert_operator successful.size, :>=, (limit / 2.0).ceil,
                    "at least half of #{limit} slots go to successful requests: #{summary(traces)}"
    refute_empty failed, "failed requests keep traces too: #{summary(traces)}"
  end
end
