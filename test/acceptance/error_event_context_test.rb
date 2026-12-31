require_relative "../test_helper"
require "json"
require "msgpack"
require "zlib"
require "stringio"
require "sidekiq"
require "ruby_apm/instrumentation/sidekiq"

# Error events carry tags, custom contexts and the transaction's attributes.
# These tests read the documents the reporter would POST.
class ErrorEventContextAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  class ReceiptJob
    def queue_name = "mailers"
    def executions = 1
    def enqueued_at = nil
  end

  class InlineAdapter; end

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

  # Flushes and returns the events in the document that was sent.
  def sent_events
    before = @bodies.size
    @reporter.flush
    assert_operator @bodies.size, :>, before, "the agent sent nothing"
    doc = MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read)
    doc["buckets"].flat_map { |b| b["events"] || [] }
  end

  def sent_event
    events = sent_events
    assert_equal 1, events.size
    events.first
  end

  def request(name = "Orders#create")
    run_request(lambda do |_|
      RubyAPM.set_transaction_name(name)
      yield
      [200, {}, []]
    end)
  end

  def failing_request(name = "Orders#create")
    assert_raises(OrderFailed) do
      request(name) do
        yield if block_given?
        raise OrderFailed, "card declined"
      end
    end
  end

  def capture(message = "stock mismatch")
    RubyAPM.capture_exception(OrderFailed.new(message))
  end

  # --- tags -----------------------------------------------------------------

  def test_set_tags_gives_the_event_string_tags
    failing_request { RubyAPM.set_tags(tenant: "acme", "plan" => :pro, seats: 42, beta: false) }

    assert_equal({ "tenant" => "acme", "plan" => "pro", "seats" => "42", "beta" => "false" }, sent_event["tags"])
  end

  def test_tags_from_several_calls_are_merged
    failing_request do
      RubyAPM.set_tags(tenant: "acme")
      RubyAPM.set_tags(plan: "pro")
    end

    assert_equal({ "tenant" => "acme", "plan" => "pro" }, sent_event["tags"])
  end

  def test_every_event_of_the_transaction_has_the_tags_whenever_they_were_set
    failing_request do
      capture
      RubyAPM.set_tags(tenant: "acme")
    end
    events = sent_events

    assert_equal 2, events.size
    events.each { |e| assert_equal({ "tenant" => "acme" }, e["tags"], e["message"]) }
  end

  def test_tag_keys_are_cut_to_32_characters_and_values_to_200
    failing_request { RubyAPM.set_tags("k" * 40 => "v" * 300, "short" => "é" * 250) }

    assert_equal({ "k" * 32 => "v" * 200, "short" => "é" * 200 }, sent_event["tags"])
  end

  def test_at_most_50_tags_are_kept
    failing_request do
      30.times { |i| RubyAPM.set_tags("first#{i}" => "x") }
      RubyAPM.set_tags((0...30).to_h { |i| ["second#{i}", "y"] })
    end

    assert_equal 50, sent_event["tags"].size
  end

  # --- contexts -------------------------------------------------------------

  def test_set_context_gives_the_event_that_context
    failing_request do
      RubyAPM.set_context("order", { id: 1 })
      RubyAPM.set_context("cart", { items: [{ sku: "A-1", qty: 2 }], coupon: nil, gift: true })
    end
    contexts = sent_event["contexts"]

    assert_equal({ "id" => 1 }, contexts["order"])
    assert_equal({ "items" => [{ "sku" => "A-1", "qty" => 2 }], "coupon" => nil, "gift" => true }, contexts["cart"])
  end

  def test_handled_events_have_the_contexts_too
    request do
      RubyAPM.set_context("order", { id: 1 })
      capture
    end

    assert_equal({ "id" => 1 }, sent_event.dig("contexts", "order"))
  end

  def test_a_context_under_8_kb_ships_whole
    note = "n" * 7_500
    failing_request { RubyAPM.set_context("order", { note: note }) }

    assert_equal({ "note" => note }, sent_event.dig("contexts", "order"))
  end

  def test_a_context_over_8_kb_of_json_ships_as_truncated
    failing_request do
      RubyAPM.set_context("big", { note: "n" * 8_500 })
      RubyAPM.set_context("order", { id: 1 })
    end
    contexts = sent_event["contexts"]

    assert_equal({ "truncated" => true }, contexts["big"])
    assert_equal({ "id" => 1 }, contexts["order"], "the other contexts are unaffected")
  end

  def test_the_8_kb_limit_counts_bytes_of_json
    failing_request { RubyAPM.set_context("order", { note: "€" * 3_000 }) } # 9,000 bytes

    assert_equal({ "truncated" => true }, sent_event.dig("contexts", "order"))
  end

  def test_context_values_that_are_not_json_types_do_not_break_the_flush
    failing_request { RubyAPM.set_context("order", { id: 1, placed_at: Time.now, state: :paid }) }
    order = sent_event.dig("contexts", "order")

    assert_equal 1, order["id"]
    assert_equal "paid", order["state"]
    assert_kind_of String, order["placed_at"]
  end

  # --- extra ----------------------------------------------------------------

  def test_add_attribute_values_ship_as_extra
    failing_request do
      RubyAPM.add_attribute(:user_id, 7)
      RubyAPM.add_attribute("region", "eu")
    end
    extra = sent_event["extra"]

    refute_nil extra, "the event has no extra"
    assert_equal 7, extra["user_id"]
    assert_equal "eu", extra["region"]
  end

  def test_sidekiq_job_events_have_queue_jid_and_adapter_in_extra
    middleware = RubyAPM::Instrumentation::Sidekiq::ServerMiddleware.new
    job = { "class" => "HardWorker", "jid" => "abc123" }
    assert_raises(OrderFailed) do
      middleware.call(Object.new, job, "critical") { raise OrderFailed, "boom" }
    end
    extra = sent_event["extra"]

    refute_nil extra, "the event has no extra"
    assert_equal ["critical", "abc123", "Sidekiq"], extra.values_at("queue", "jid", "adapter")
  end

  def test_active_job_events_have_queue_and_adapter_in_extra
    assert_raises(OrderFailed) do
      ActiveSupport::Notifications.instrument("perform.active_job", job: ReceiptJob.new, adapter: InlineAdapter.new) do
        RubyAPM.add_attribute("receipt", 99)
        raise OrderFailed, "boom"
      end
    end
    extra = sent_event["extra"]

    refute_nil extra, "the event has no extra"
    assert_equal ["mailers", "InlineAdapter", 99], extra.values_at("queue", "adapter", "receipt")
    refute extra.key?("__owner"), "the agent's own bookkeeping is not sent"
  end

  # --- isolation ------------------------------------------------------------

  def set_everything
    RubyAPM.set_tags(tenant: "acme")
    RubyAPM.set_context("order", { id: 1 })
    RubyAPM.add_attribute("cart_id", 5)
  end

  def assert_clean(event)
    assert_empty event["tags"] || {}
    assert_empty event["contexts"] || {}
    refute (event["extra"] || {}).key?("cart_id")
  end

  def test_the_next_requests_events_do_not_have_them
    failing_request("Orders#create") { set_everything }
    failing_request("Orders#update")
    events = sent_events.to_h { |e| [e["tx"], e] }

    assert_equal({ "tenant" => "acme" }, events.fetch("Orders#create")["tags"])
    assert_clean events.fetch("Orders#update")
  end

  def test_a_transaction_without_errors_does_not_leave_them_behind
    request { set_everything }
    failing_request("Orders#update")
    RubyAPM.capture_exception(RuntimeError.new("outside any transaction"))
    events = sent_events

    assert_equal 2, events.size
    events.each { |e| assert_clean e }
  end

  def test_in_transaction_keeps_its_tags_to_itself
    RubyAPM.in_transaction("Import") do
      set_everything
      capture("first")
    end
    RubyAPM.in_transaction("Export") { capture("second") }
    events = sent_events.to_h { |e| [e["tx"], e] }

    assert_equal({ "tenant" => "acme" }, events.fetch("Import")["tags"])
    assert_equal({ "id" => 1 }, events.fetch("Import").dig("contexts", "order"))
    assert_clean events.fetch("Export")
  end

  def test_setting_them_outside_a_transaction_does_not_raise
    RubyAPM.set_tags(tenant: "acme")
    RubyAPM.set_context("order", { id: 1 })
  end
end
