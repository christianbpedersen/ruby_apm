require "test_helper"
require "json"
require "msgpack"
require "zlib"
require "stringio"

# Web error events carry the request: method, URL, query and a few headers.
# These tests run requests through the middleware without Rails and read the
# documents the reporter would POST.
class ErrorEventRequestAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  ALLOWED_HEADERS = %w[User-Agent Referer Accept Accept-Language Content-Type Content-Length Host].freeze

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

  # Flushes and returns the document that was sent, as the server decodes it.
  def sent_document
    @reporter.flush
    refute_empty @bodies, "nothing was sent"
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read)
  end

  def events_in(document)
    document.fetch("buckets").flat_map { |b| b.fetch("events") }
  end

  def sent_event
    events = events_in(sent_document)
    assert_equal 1, events.size
    events.first
  end

  def request_of(event)
    assert_kind_of Hash, event["request"], "a web event carries `request`"
    event["request"]
  end

  # The query may be sent as a map or as a query string; both read the same.
  def query_of(event)
    query = request_of(event)["query"]
    refute_nil query, "`request` has no `query`"
    query.is_a?(String) ? Rack::Utils.parse_nested_query(query) : query
  end

  def raising_app
    lambda do |_env|
      RubyAPM.set_transaction_name("Orders#create")
      raise OrderFailed, "card declined"
    end
  end

  def failing_request(url = "http://shop.example.com/orders", env = {}, app: raising_app)
    env = Rack::MockRequest.env_for(url, { "HTTP_HOST" => "shop.example.com" }.merge(env))
    assert_raises(OrderFailed) { RubyAPM::Middleware.new(app).call(env) }
  end

  def raised(message)
    raise OrderFailed, message
  rescue OrderFailed => e
    e
  end

  # --- method, url, request_id ----------------------------------------------

  def test_a_web_event_carries_method_and_url
    failing_request("https://shop.example.com/orders/42/pay?page=2", { method: "POST" })
    request = request_of(sent_event)

    assert_equal "POST", request["method"]
    assert_equal "https://shop.example.com/orders/42/pay", request["url"]
  end

  def test_the_url_has_a_redacted_path
    failing_request("http://shop.example.com/password/reset/abc123def456ghi789jkl012")
    document = sent_document

    assert_equal "http://shop.example.com/password/reset/:redacted", request_of(events_in(document).first)["url"]
    refute_includes JSON.generate(document), "abc123def456ghi789jkl012"
  end

  def test_the_request_id_set_further_down_the_stack_is_sent
    # ActionDispatch::RequestId runs inside this middleware and sets the env key.
    app = lambda do |env|
      env["action_dispatch.request_id"] = "req-7f3a9c"
      raising_app.call(env)
    end
    failing_request(app: app)

    assert_equal "req-7f3a9c", request_of(sent_event)["request_id"]
  end

  def test_each_event_has_its_own_request
    failing_request("http://shop.example.com/orders/1?page=1")
    failing_request("http://shop.example.com/orders/2?page=2", { method: "PUT" })
    events = events_in(sent_document)

    seen = events.map { |e| [request_of(e)["method"], request_of(e)["url"], query_of(e)["page"]] }
    assert_equal [["GET", "http://shop.example.com/orders/1", "1"], ["PUT", "http://shop.example.com/orders/2", "2"]],
                 seen.sort_by { |_, url, _| url }
  end

  def test_a_handled_event_carries_the_request
    app = lambda do |_env|
      RubyAPM.set_transaction_name("Orders#update")
      RubyAPM.capture_exception(raised("stock mismatch"))
      [200, {}, []]
    end
    RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("http://shop.example.com/orders/7?page=3"))
    event = sent_event

    assert_equal true, event["handled"]
    assert_equal "http://shop.example.com/orders/7", request_of(event)["url"]
    assert_equal "3", query_of(event)["page"]
  end

  def test_a_500_without_an_exception_carries_the_request
    app = ->(_env) { [500, {}, []] }
    RubyAPM::Middleware.new(app).call(Rack::MockRequest.env_for("http://shop.example.com/health", method: "HEAD"))
    request = request_of(sent_event)

    assert_equal "HEAD", request["method"]
    assert_equal "http://shop.example.com/health", request["url"]
  end

  # --- headers --------------------------------------------------------------

  def test_the_listed_headers_are_sent
    failing_request("http://shop.example.com/orders", {
      method: "POST", input: '{"a":1}',
      "CONTENT_TYPE" => "application/json", "CONTENT_LENGTH" => "7",
      "HTTP_USER_AGENT" => "Mozilla/5.0 (Test)", "HTTP_REFERER" => "http://shop.example.com/cart",
      "HTTP_ACCEPT" => "text/html", "HTTP_ACCEPT_LANGUAGE" => "da-DK,da;q=0.9"
    })
    headers = request_of(sent_event)["headers"]

    assert_equal({
      "User-Agent" => "Mozilla/5.0 (Test)", "Referer" => "http://shop.example.com/cart", "Accept" => "text/html",
      "Accept-Language" => "da-DK,da;q=0.9", "Content-Type" => "application/json", "Content-Length" => "7",
      "Host" => "shop.example.com"
    }, headers.to_h.transform_values(&:to_s))
  end

  def test_no_other_header_is_sent
    app = lambda do |_env|
      RubyAPM.set_transaction_name("Sessions#create")
      [500, { "set-cookie" => "session=response-cookie-secret", "content-type" => "text/html" }, []]
    end
    env = Rack::MockRequest.env_for("http://shop.example.com/login",
                                    "HTTP_HOST" => "shop.example.com",
                                    "HTTP_USER_AGENT" => "Mozilla/5.0 (Test)",
                                    "HTTP_AUTHORIZATION" => "Bearer authorization-secret",
                                    "HTTP_PROXY_AUTHORIZATION" => "Basic proxy-secret",
                                    "HTTP_COOKIE" => "session=request-cookie-secret",
                                    "HTTP_SET_COOKIE" => "session=set-cookie-secret",
                                    "HTTP_X_API_KEY" => "api-key-secret",
                                    "HTTP_X_CUSTOM" => "custom-header-value")
    RubyAPM::Middleware.new(app).call(env)
    document = sent_document
    headers = request_of(events_in(document).first)["headers"]

    assert_equal "Mozilla/5.0 (Test)", headers["User-Agent"]
    assert_empty headers.keys - ALLOWED_HEADERS
    json = JSON.generate(document)
    %w[authorization-secret proxy-secret request-cookie-secret set-cookie-secret response-cookie-secret
       api-key-secret custom-header-value].each { |secret| refute_includes json, secret }
  end

  # --- query filtering without Rails ----------------------------------------

  def test_sensitive_query_params_are_filtered_without_rails
    sensitive = %w[password token secret key auth crypt salt otp ssn cvv
                   password_confirmation access_token client_secret api_key]
    pairs = sensitive.each_with_index.map { |name, i| "#{name}=hidden-value-#{i}-end" }
    failing_request("http://shop.example.com/orders?#{pairs.join('&')}&page=2&q=red+shoes")
    document = sent_document
    query = query_of(events_in(document).first)

    sensitive.each { |name| assert_equal "[FILTERED]", query[name], "#{name} should be filtered" }
    assert_equal "2", query["page"]
    assert_equal "red shoes", query["q"]
    refute_includes JSON.generate(document), "hidden-value"
  end

  def test_nested_sensitive_query_params_are_filtered
    failing_request("http://shop.example.com/orders?user%5Bpassword%5D=hunter2&user%5Bname%5D=ann")
    document = sent_document
    query = query_of(events_in(document).first)

    assert_equal({ "password" => "[FILTERED]", "name" => "ann" }, query["user"])
    refute_includes JSON.generate(document), "hunter2"
  end

  def test_a_query_that_cannot_be_nested_still_sends_the_event_without_secrets
    failing_request("http://shop.example.com/orders?x=1&x%5By%5D=2&password=hunter2&bad=%FF")
    document = sent_document

    assert_equal "http://shop.example.com/orders", request_of(events_in(document).first)["url"]
    refute_includes JSON.generate(document), "hunter2"
  end

  # --- jobs and unattributed errors -----------------------------------------

  def test_job_and_unattributed_events_have_no_request
    failing_request
    assert_raises(OrderFailed) { RubyAPM.in_transaction("ReceiptJob") { raise OrderFailed, "job failed" } }
    RubyAPM.capture_exception(raised("in a thread"))
    events = events_in(sent_document).to_h { |e| [e["tx"], e] }

    assert_equal ["Background/unattributed", "Orders#create", "ReceiptJob"], events.keys.sort
    request_of(events["Orders#create"])
    assert_nil events["ReceiptJob"]["request"]
    assert_nil events["Background/unattributed"]["request"]
  end
end
