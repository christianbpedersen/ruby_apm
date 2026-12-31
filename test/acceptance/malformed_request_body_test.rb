require "test_helper"

# The agent's suite has no Action Pack, so the class Rails raises for a body it
# cannot parse is stood in for under its real name. Matching is by class name.
unless defined?(ActionDispatch::Http::Parameters::ParseError)
  module ActionDispatch
    module Http
      module Parameters
        class ParseError < StandardError; end
      end
    end
  end
end

# Acceptance: a client sending a malformed request body is not an application
# error. The requests behave as in Rails: the exception passes through the
# process_action notification, which reports the status it maps to, and is
# turned into that response inside the middleware.
class MalformedRequestBodyAgentAcceptanceTest < RubyAPMTest
  PARSE_ERROR = "ActionDispatch::Http::Parameters::ParseError"
  TX = "OrdersController#create"

  def setup
    super
    @ignored = RubyAPM.config.ignored_errors.dup
    @apdex_t = RubyAPM.config.apdex_t
    RubyAPM.config.apdex_t = 60_000.0 # only an error can frustrate
  end

  def teardown
    RubyAPM.config.ignored_errors = @ignored
    RubyAPM.config.apdex_t = @apdex_t
  end

  # As ActionController::Instrumentation does, +raises_as+ is the status the
  # notification carries when the action raises.
  def process_action(raises_as:, &action)
    payload = { controller: "OrdersController", action: "create", format: :json, method: "POST" }
    ActiveSupport::Notifications.instrument("process_action.action_controller", payload) do
      action.call
      payload[:status] = 201
    rescue StandardError
      payload[:status] = raises_as
      raise
    end
  end

  def malformed_body_request
    app = lambda do |env|
      process_action(raises_as: 400) { raise ActionDispatch::Http::Parameters::ParseError, "unexpected character" }
      [201, {}, []]
    rescue ActionDispatch::Http::Parameters::ParseError => e
      env["action_dispatch.exception"] = e
      [400, {}, []]
    end
    status, = run_request(app, "/orders")
    assert_equal 400, status
  end

  def test_a_malformed_body_is_not_an_error
    malformed_body_request
    bucket, = drained
    stat = bucket.transactions[[:web, TX]]
    assert_equal 1, stat.count
    assert_empty bucket.errors
    assert_empty bucket.events
    assert_equal 0, stat.errors
    assert_equal [1, 0, 0], stat.apdex
  end

  def test_the_apps_own_json_parser_error_is_still_recorded
    malformed_body_request
    assert_raises(JSON::ParserError) { run_request(->(_) { process_action(raises_as: 500) { JSON.parse("{bad") } }, "/orders") }
    bucket, = drained
    assert_equal ["JSON::ParserError"], bucket.errors.values.map { |e| e["class"] }
    assert_equal 1, bucket.transactions[[:web, TX]].errors
    assert_equal [1, 0, 1], bucket.transactions[[:web, TX]].apdex
  end

  def test_removing_the_class_from_ignored_errors_records_it_again
    assert RubyAPM.config.ignored_errors.delete(PARSE_ERROR), "#{PARSE_ERROR} is not ignored by default"
    malformed_body_request
    bucket, = drained
    assert_equal [PARSE_ERROR], bucket.errors.values.map { |e| e["class"] }
    assert_equal 1, bucket.transactions[[:web, TX]].errors
  end
end
