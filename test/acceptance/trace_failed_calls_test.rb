require "test_helper"
require "socket"
require "msgpack"
require "zlib"
require "stringio"

# Acceptance: a trace says which outbound call failed, and how.
#
# Real calls on real sockets; the assertions read the trace in the document the
# reporter would POST. The ticket does not name the new attrs, so these tests
# accept any attr whose name mentions "fail" or "error" as the failure mark, and
# look for the exception class among the attr values.
class TraceFailedCallsAcceptanceTest < RubyAPMTest
  HOST = "127.0.0.1"

  # A dependency on a real socket. The path says how it behaves.
  class Upstream
    attr_reader :port

    def initialize
      @server = TCPServer.new(HOST, 0)
      @port = @server.addr[1]
      @threads = []
      @acceptor = Thread.new do
        loop { @threads << Thread.new(@server.accept) { |socket| serve(socket) } }
      rescue IOError, SystemCallError
        # closed
      end
    end

    def close
      @server.close
      [@acceptor, *@threads].each { |t| t.kill.join }
    end

    private

    def serve(socket)
      line = socket.gets.to_s
      while (header = socket.gets) && header != "\r\n"; end

      case line.split[1]
      when "/slow" then sleep 5
      when "/reset" then socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
      when "/hangup" then nil
      when %r{\A/status/(\d+)\z}
        socket.write("HTTP/1.1 #{$1} Status\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      end
    ensure
      socket.close
    end
  end

  def setup
    super
    @threshold_before = RubyAPM.config.trace_threshold
    RubyAPM.config.trace_threshold = 0
    @upstream = Upstream.new
  end

  def teardown
    @upstream.close
    RubyAPM.config.trace_threshold = @threshold_before
  end

  # --- 5xx ----------------------------------------------------------------

  def test_a_5xx_call_is_marked_failed_in_the_trace_and_keeps_its_status
    nodes = traced_calls { [500, 502, 503].each { |code| get("/status/#{code}") } }

    assert_equal %w[500 502 503], nodes.map { |n| attrs(n)["status"].to_s }
    nodes.each do |node|
      assert failure_marked?(attrs(node)), "marked as failed: #{node.inspect}"
      refute_match(/Error|Timeout|Errno/, attrs(node).except("url").values.join(" "), "nothing was raised")
    end
  end

  # --- no response ----------------------------------------------------------

  def test_a_rescued_timeout_in_a_successful_request_is_marked_with_its_exception_class
    message = nil
    trace = traced_request do
      get("/slow", read_timeout: 0.2)
    rescue Net::ReadTimeout => e
      message = e.message
    end

    assert_nil trace["error"], "the request succeeded"
    assert_equal 200, trace["status"]
    node = external_nodes(trace).fetch(0)
    assert failure_marked?(attrs(node)), "marked as failed: #{node.inspect}"
    assert_includes attrs(node).values, "Net::ReadTimeout"
    assert_nil attrs(node)["status"]
    assert_equal "http://#{HOST}:#{@upstream.port}/slow", attrs(node)["url"]
    refute_includes node.to_s, message, "exception messages are not sent"
  end

  def test_a_timeout_that_fails_the_request_is_marked_with_its_exception_class
    trace = traced_request(raises: Net::ReadTimeout) { get("/slow", read_timeout: 0.2) }

    node = external_nodes(trace).fetch(0)
    assert failure_marked?(attrs(node)), "marked as failed: #{node.inspect}"
    assert_includes attrs(node).values, "Net::ReadTimeout"
  end

  def test_a_reset_or_closed_connection_is_marked_with_the_class_that_was_raised
    %w[/reset /hangup].each do |path|
      raised = nil
      nodes = traced_calls do
        get(path)
      rescue Errno::ECONNRESET, EOFError => e
        raised = e.class.name
      end

      assert raised, "#{path} raised"
      assert failure_marked?(attrs(nodes.fetch(0))), "#{path} marked as failed: #{nodes.inspect}"
      assert_includes attrs(nodes.fetch(0)).values, raised, path
    end
  end

  # --- connections that could not be opened --------------------------------

  def test_a_refused_connection_is_marked_with_its_exception_class
    port = closed_port
    nodes = traced_calls do
      Net::HTTP.start(HOST, port) { |http| http.get("/x") }
    rescue Errno::ECONNREFUSED
      # the app copes
    end

    assert_equal ["External/#{HOST}/CONNECT"], nodes.map(&:first)
    assert failure_marked?(attrs(nodes.first)), "marked as failed: #{nodes.first.inspect}"
    assert_includes attrs(nodes.first).values, "Errno::ECONNREFUSED"
  end

  def test_a_connect_timeout_is_marked_with_its_exception_class
    nodes = traced_calls do
      replacing(TCPSocket, :open, ->(*, **) { raise Errno::ETIMEDOUT }) do
        Net::HTTP.start(HOST, @upstream.port) { |http| http.get("/status/200") }
      end
    rescue Errno::ETIMEDOUT, Net::OpenTimeout => e
      @raised = e.class.name
    end

    assert_equal ["External/#{HOST}/CONNECT"], nodes.map(&:first)
    assert failure_marked?(attrs(nodes.first)), "marked as failed: #{nodes.first.inspect}"
    assert_includes attrs(nodes.first).values, @raised
  end

  # --- calls that did not fail ---------------------------------------------

  def test_only_the_failed_call_is_marked_among_2xx_to_4xx_calls
    codes = %w[200 201 302 400 404 429 499]
    nodes = traced_calls do
      codes.each { |code| get("/status/#{code}") }
      get("/status/500")
    end

    *good, bad = nodes
    assert failure_marked?(attrs(bad)), "the 500 is marked: #{bad.inspect}"
    assert_equal codes, good.map { |n| attrs(n)["status"].to_s }
    good.each do |node|
      refute failure_marked?(attrs(node)), "not a failure: #{node.inspect}"
      extra = attrs(node).except("url", "status").values.reject { |v| v.nil? || v == false }
      assert_empty extra, "nothing new on a good call: #{node.inspect}"
    end
  end

  def test_an_exception_from_the_callers_response_block_is_not_the_calls_failure
    nodes = traced_calls do
      %w[200 503].each do |code|
        Net::HTTP.start(HOST, @upstream.port) do |http|
          http.request(Net::HTTP::Get.new("/status/#{code}")) { raise ArgumentError, "app bug" }
        end
      rescue ArgumentError
        # the app's own error
      end
    end

    ok, unavailable = nodes
    assert failure_marked?(attrs(unavailable)), "the 503 is marked: #{unavailable.inspect}"
    refute failure_marked?(attrs(ok)), "the 200 is not: #{ok.inspect}"
    nodes.each { |n| refute_includes attrs(n).values, "ArgumentError" }
  end

  # --- release --------------------------------------------------------------

  # The server and Shopwell install a tagged release of the agent.
  def test_the_agent_version_is_bumped
    assert_operator Gem::Version.new(RubyAPM::VERSION), :>, Gem::Version.new("0.2.7")
  end

  private

  def get(path, read_timeout: 2)
    Net::HTTP.start(HOST, @upstream.port, read_timeout: read_timeout, max_retries: 0) { |http| http.get(path) }
  end

  def closed_port
    server = TCPServer.new(HOST, 0)
    server.addr[1]
  ensure
    server&.close
  end

  # Swaps a class method for the duration of the block.
  def replacing(object, name, replacement)
    original = object.method(name)
    verbose, $VERBOSE = $VERBOSE, nil
    object.define_singleton_method(name, &replacement)
    yield
  ensure
    object.define_singleton_method(name, original)
    $VERBOSE = verbose
  end

  # Runs the block inside a web request and returns the trace the agent sends.
  def traced_request(raises: nil)
    app = lambda do |_env|
      RubyAPM.set_transaction_name("OrdersController#create")
      yield
      [200, {}, ["ok"]]
    end
    raises ? assert_raises(raises) { run_request(app) } : run_request(app)

    traces = flushed_document["traces"]
    assert_equal 1, traces.size
    traces.first
  end

  def traced_calls(&work)
    external_nodes(traced_request(&work))
  end

  # A tree node is [name, category, start, duration, children, attrs?].
  def external_nodes(trace)
    walk = ->(node) { [node, *node[4].flat_map { |child| walk.(child) }] }
    walk.(trace["tree"]).select { |node| node[1] == "external" }
  end

  def attrs(node)
    node[5] || {}
  end

  def failure_marked?(attrs)
    attrs.any? { |key, value| key.to_s.match?(/fail|error/i) && value && value != 0 }
  end

  # What the agent would POST.
  def flushed_document
    sent = nil
    reporter = RubyAPM.reporter
    reporter.define_singleton_method(:post) { |body| sent = body; true }
    assert reporter.flush
    MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(sent)).read)
  ensure
    reporter.singleton_class.send(:remove_method, :post)
  end
end
