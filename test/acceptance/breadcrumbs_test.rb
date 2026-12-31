require_relative "../test_helper"
require "active_support"
require "active_support/cache"
require "json"
require "msgpack"
require "net/http"
require "socket"
require "zlib"
require "stringio"

# Acceptance: each error event carries the breadcrumbs that led to it. These
# tests read the documents the reporter would POST. A breadcrumb is a map with
# "ts" (epoch seconds, like the event's), "category", "message", "level" and
# optionally "data", listed oldest first in the event's "breadcrumbs".
class BreadcrumbsAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  MARKED_LEVELS = %w[warn warning error fatal].freeze

  # A dependency on a real socket: /status/N answers N, /hangup answers nothing.
  class Upstream
    attr_reader :port

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @acceptor = Thread.new do
        loop { serve(@server.accept) }
      rescue IOError, SystemCallError
        # closed
      end
    end

    def close
      @server.close
      @acceptor.kill.join
    end

    private

    def serve(socket)
      line = socket.gets.to_s
      length = 0
      while (header = socket.gets) && header != "\r\n"
        length = header.split(":", 2).last.to_i if header.downcase.start_with?("content-length:")
      end
      socket.read(length) if length.positive?
      if (status = line.split[1].to_s[%r{\A/status/(\d+)}, 1])
        socket.write("HTTP/1.1 #{status} Status\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      end
    ensure
      socket.close
    end
  end

  def setup
    super
    @reporter = RubyAPM::Reporter.new(RubyAPM.config, RubyAPM.aggregator)
    @bodies = []
    bodies = @bodies
    @reporter.define_singleton_method(:post) do |body|
      bodies << body
      true
    end
  end

  # --- helpers ---------------------------------------------------------------

  # Flushes and returns the events in the document that was sent.
  def sent_events
    before = @bodies.size
    @reporter.flush
    assert_operator @bodies.size, :>, before, "the agent sent nothing"
    doc = MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read)
    doc["buckets"].flat_map { |b| b["events"] || [] }
  end

  def only_event
    events = sent_events
    assert_equal 1, events.size
    events.first
  end

  def crumbs_of(event)
    assert_kind_of Array, event["breadcrumbs"], "the event carries no breadcrumbs"
    event["breadcrumbs"]
  end

  def messages_of(event) = crumbs_of(event).map { |c| c["message"] }

  def web(name = "Orders#create")
    run_request(lambda do |_|
      RubyAPM.set_transaction_name(name)
      yield
      [200, {}, []]
    end)
  end

  def failing_web(name = "Orders#create", message = "card declined")
    assert_raises(OrderFailed) do
      web(name) do
        yield
        raise OrderFailed, message
      end
    end
  end

  def note(message, **options)
    RubyAPM.add_breadcrumb(message, category: "payment", **options)
  end

  def with_upstream
    upstream = Upstream.new
    yield upstream.port
  ensure
    upstream&.close
  end

  def sql(statement)
    ActiveRecord::Base.connection.execute(statement)
  end

  # --- the breadcrumb itself -------------------------------------------------

  def test_add_breadcrumb_puts_message_category_data_level_and_time_on_the_event
    started = Time.now.to_f
    failing_web { RubyAPM.add_breadcrumb("Charged card", category: "payment", data: { amount: 5 }) }
    event = only_event
    crumbs = crumbs_of(event)

    assert_equal 1, crumbs.size
    crumb = crumbs.first
    assert_equal "Charged card", crumb["message"]
    assert_equal "payment", crumb["category"]
    assert_equal({ "amount" => 5 }, crumb["data"])
    assert_kind_of String, crumb["level"]
    refute_empty crumb["level"]
    refute_includes MARKED_LEVELS, crumb["level"], "an ordinary breadcrumb is not a warning"
    assert_kind_of Numeric, crumb["ts"]
    assert_operator crumb["ts"], :>=, started - 0.01
    assert_operator crumb["ts"], :<=, event["ts"] + 0.01
  end

  def test_data_is_optional
    failing_web { note("no data") }
    crumb = crumbs_of(only_event).first

    assert_equal "no data", crumb["message"]
    assert_empty Array(crumb["data"])
  end

  def test_data_that_cannot_be_serialized_does_not_stop_the_event_being_sent
    failing_web { note("odd data", data: { record: Object.new, at: Time.now, amount: 5 }) }
    crumb = crumbs_of(only_event).first

    assert_equal "odd data", crumb["message"]
    assert_equal 5, crumb["data"]["amount"]
  end

  def test_breadcrumbs_are_oldest_first
    failing_web do
      %w[first second third].each do |m|
        note(m)
        sleep 0.02
      end
    end
    crumbs = crumbs_of(only_event)

    assert_equal %w[first second third], crumbs.map { |c| c["message"] }
    times = crumbs.map { |c| c["ts"] }
    assert_equal times.sort, times
    assert_operator times.last - times.first, :>=, 0.03, "each breadcrumb has its own time"
  end

  # --- the last 50 -----------------------------------------------------------

  def test_only_the_last_50_breadcrumbs_are_kept
    failing_web { 60.times { |i| note("step #{i}") } }

    assert_equal (10..59).map { |i| "step #{i}" }, messages_of(only_event)
  end

  def test_the_50_are_shared_by_automatic_and_manual_breadcrumbs
    failing_web do
      note("oldest")
      49.times { |i| note("step #{i}") }
      sql("SELECT COUNT(*) FROM widgets")
    end
    crumbs = crumbs_of(only_event)

    assert_equal 50, crumbs.size
    refute_includes crumbs.map { |c| c["message"] }, "oldest"
    assert_equal "step 0", crumbs.first["message"]
    assert_equal "query", crumbs.last["category"]
  end

  def test_a_long_job_does_not_grow_memory_with_its_breadcrumbs
    RubyAPM.in_transaction("ImportJob") do
      100.times { |i| note("warm up #{i}") }
      GC.start
      before = GC.stat(:heap_live_slots)
      100_000.times { |i| note("row #{i}", data: { row: i }) }
      GC.start
      grown = GC.stat(:heap_live_slots) - before

      assert_operator grown, :<, 50_000, "100,000 breadcrumbs left #{grown} more live objects"
    end
  end

  # --- SQL -------------------------------------------------------------------

  def test_sql_becomes_a_query_breadcrumb_with_the_obfuscated_sql_only
    statement = "SELECT * FROM widgets WHERE name = 'hunter2-literal' AND price = 987654"
    failing_web do
      sql(statement)
      Widget.where(name: "bound-secret").to_a
    end
    event = only_event
    crumbs = crumbs_of(event)

    assert_equal %w[query query], crumbs.map { |c| c["category"] }
    assert_includes crumbs.first["message"], RubyAPM::SqlObfuscator.call(statement).sql
    json = JSON.generate(crumbs)
    %w[hunter2-literal 987654 bound-secret].each { |literal| refute_includes json, literal }
  end

  def test_a_query_that_fails_is_still_a_breadcrumb
    assert_raises(ActiveRecord::StatementInvalid) do
      web { sql("SELECT * FROM no_such_table WHERE token = 'tok-literal'") }
    end
    crumbs = crumbs_of(only_event)

    assert_equal ["query"], crumbs.map { |c| c["category"] }
    assert_includes crumbs.first["message"], "no_such_table"
    refute_includes JSON.generate(crumbs), "tok-literal"
  end

  # --- outbound HTTP ---------------------------------------------------------

  def test_external_calls_become_http_breadcrumbs_with_method_host_path_and_status
    path = "/status/503/charges/12345/sk_LiveSECRET99"
    with_upstream do |port|
      failing_web do
        Net::HTTP.start("127.0.0.1", port) do |http|
          http.post("#{path}?api_key=QUERYSECRET", "card=BODYSECRET", "Authorization" => "Bearer HEADERSECRET")
        end
      end
    end
    crumbs = crumbs_of(only_event)

    assert_equal ["http"], crumbs.map { |c| c["category"] }
    described = JSON.generate(crumbs.first.values_at("message", "data"))
    assert_match(/\bPOST\b/, described)
    assert_includes described, "127.0.0.1"
    assert_includes described, RubyAPM::Redact.outbound_path(path)
    assert_match(/\b503\b/, described)
    json = JSON.generate(crumbs)
    %w[sk_LiveSECRET99 12345 QUERYSECRET BODYSECRET HEADERSECRET].each { |secret| refute_includes json, secret }
  end

  def test_each_external_call_is_its_own_breadcrumb
    with_upstream do |port|
      failing_web do
        Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/status/201/first"))
        Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/status/404/second"))
      end
    end
    first, second = crumbs_of(only_event).map { |c| JSON.generate(c.values_at("message", "data")) }

    assert_match(/\bGET\b/, first)
    assert_match(/first/, first)
    assert_match(/\b201\b/, first)
    assert_match(/second/, second)
    assert_match(/\b404\b/, second)
  end

  def test_a_call_that_gets_no_response_is_still_a_breadcrumb
    with_upstream do |port|
      failing_web do
        Net::HTTP.start("127.0.0.1", port) { |http| http.post("/hangup", "x") }
      rescue IOError, SystemCallError
        # the app carries on and fails later
      end
    end
    crumbs = crumbs_of(only_event)

    assert_equal ["http"], crumbs.map { |c| c["category"] }
    described = JSON.generate(crumbs.first.values_at("message", "data"))
    assert_match(/\bPOST\b/, described)
    assert_includes described, "/hangup"
  end

  # --- cache -----------------------------------------------------------------

  def test_cache_operations_become_cache_breadcrumbs_in_order_with_the_rest
    store = ActiveSupport::Cache::MemoryStore.new
    failing_web do
      note("start")
      store.write("greeting", "hello")
      sql("SELECT COUNT(*) FROM widgets")
      store.read("greeting")
      note("end")
    end

    assert_equal %w[payment cache query cache payment], crumbs_of(only_event).map { |c| c["category"] }
  end

  # --- which breadcrumbs an event gets ---------------------------------------

  def test_a_handled_error_gets_only_the_breadcrumbs_that_came_before_it
    web do
      note("before")
      RubyAPM.capture_exception(OrderFailed.new("first problem"))
      note("between")
      RubyAPM.capture_exception(OrderFailed.new("second problem"))
      note("after")
    end
    events = sent_events.to_h { |e| [e["message"], e] }

    assert_equal ["before"], messages_of(events.fetch("first problem"))
    assert_equal %w[before between], messages_of(events.fetch("second problem"))
  end

  def test_breadcrumbs_do_not_carry_over_to_the_next_request
    web { note("from a successful request") }
    failing_web("Orders#create", "first") { note("from the first failure") }
    failing_web("Orders#create", "second") { note("from the second failure") }
    events = sent_events.to_h { |e| [e["message"], e] }

    assert_equal ["from the first failure"], messages_of(events.fetch("first"))
    assert_equal ["from the second failure"], messages_of(events.fetch("second"))
  end

  def test_breadcrumbs_do_not_carry_over_to_the_next_job
    RubyAPM.in_transaction("FirstJob") do
      note("from the first job")
      sql("SELECT COUNT(*) FROM widgets")
    end
    assert_raises(OrderFailed) do
      RubyAPM.in_transaction("SecondJob") do
        note("from the second job")
        raise OrderFailed, "job broke"
      end
    end

    assert_equal ["from the second job"], messages_of(only_event)
  end

  def test_a_nested_transaction_shares_the_outer_one_s_breadcrumbs
    assert_raises(OrderFailed) do
      RubyAPM.in_transaction("OuterJob") do
        note("outer")
        RubyAPM.in_transaction("inner") { note("inner") }
        raise OrderFailed, "job broke"
      end
    end

    assert_equal %w[outer inner], messages_of(only_event)
  end

  def test_breadcrumbs_added_outside_a_transaction_do_not_reach_the_next_one
    note("between requests")
    sql("SELECT COUNT(*) FROM widgets")
    failing_web { note("inside") }

    assert_equal ["inside"], messages_of(only_event)
  end
end
