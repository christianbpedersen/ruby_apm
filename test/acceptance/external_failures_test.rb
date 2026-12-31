require "test_helper"
require "socket"

# Acceptance: the agent reports, per external segment per minute, how many
# calls failed (HTTP 5xx, or no response).
#
# The ticket does not name the new segment field, so these tests find it as
# the one key a Segment carries beyond the v1 ones, and require it to be
# documented in docs/PROTOCOL.md.
class ExternalFailuresAcceptanceTest < RubyAPMTest
  V1_SEGMENT_KEYS = %w[name cat count total excl min max txns].freeze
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
      length = 0
      while (header = socket.gets) && header != "\r\n"
        length = header.split(":", 2).last.to_i if header.downcase.start_with?("content-length:")
      end
      socket.read(length) if length.positive?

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
    @upstream = Upstream.new
  end

  def teardown
    @upstream.close
  end

  # --- what counts as a failure ------------------------------------------

  def test_5xx_responses_are_counted_as_failures
    in_job { [500, 502, 503, 504].each { |code| get("/status/#{code}") } }
    assert_calls_and_failures 4, 4
  end

  def test_successes_redirects_and_4xx_are_not_failures
    in_job do
      [200, 201, 302, 400, 404, 422, 429, 499].each { |code| get("/status/#{code}") }
      get("/status/500") # proves failures are reported at all
    end
    assert_calls_and_failures 9, 1
  end

  def test_a_read_timeout_is_a_failure_and_still_raises
    in_job { assert_raises(Net::ReadTimeout) { get("/slow", read_timeout: 0.2) } }
    assert_calls_and_failures 1, 1
  end

  def test_a_connection_reset_is_a_failure
    in_job { assert_raises(Errno::ECONNRESET, EOFError) { get("/reset") } }
    assert_calls_and_failures 1, 1
  end

  def test_a_connection_closed_without_a_response_is_a_failure
    in_job { assert_raises(EOFError, Errno::ECONNRESET) { get("/hangup") } }
    assert_calls_and_failures 1, 1
  end

  def test_refused_connection_with_get_response_is_a_failure
    port = closed_port
    in_job { assert_raises(Errno::ECONNREFUSED) { Net::HTTP.get_response(URI("http://#{HOST}:#{port}/x")) } }
    assert_calls_and_failures 1, 1
  end

  # The connection fails in Net::HTTP.start, before any request is made. This
  # is how Faraday and most SDKs open connections.
  def test_refused_connection_inside_http_start_is_a_failure
    port = closed_port
    in_job do
      assert_raises(Errno::ECONNREFUSED) { Net::HTTP.start(HOST, port) { |http| http.get("/x") } }
    end
    assert_calls_and_failures 1, 1
  end

  def test_a_connect_timeout_is_a_failure
    in_job do
      replacing(TCPSocket, :open, ->(*, **) { raise Errno::ETIMEDOUT }) do
        assert_raises(Errno::ETIMEDOUT, Net::OpenTimeout) do
          Net::HTTP.start(HOST, @upstream.port) { |http| http.get("/status/200") }
        end
      end
    end
    assert_calls_and_failures 1, 1
  end

  def test_a_call_on_a_connection_opened_on_demand_is_counted_once
    in_job do
      Net::HTTP.get_response(URI("http://#{HOST}:#{@upstream.port}/status/200"))
      Net::HTTP.get_response(URI("http://#{HOST}:#{@upstream.port}/status/502"))
    end
    assert_calls_and_failures 2, 1
  end

  # The status decides, not whether the caller's response block raised.
  def test_an_exception_in_the_callers_block_does_not_change_the_outcome
    in_job do
      [200, 503].each do |code|
        assert_raises(ArgumentError) do
          Net::HTTP.start(HOST, @upstream.port) do |http|
            http.request(Net::HTTP::Get.new("/status/#{code}")) { raise ArgumentError, "app bug" }
          end
        end
      end
    end
    assert_calls_and_failures 2, 1
  end

  # --- every transaction, traced or not ----------------------------------

  def test_rescued_failures_in_untraced_requests_are_counted_without_an_error
    with_config(trace_threshold: 3_600_000.0) do
      app = lambda do |_env|
        RubyAPM.set_transaction_name("CheckoutsController#create")
        get("/status/502")
        begin
          get("/slow", read_timeout: 0.2)
        rescue Net::ReadTimeout
          # the app copes
        end
        [200, {}, ["ok"]]
      end
      run_request(app)

      doc = flushed_document
      assert_empty doc["traces"], "nothing was traced"
      tx = transactions(doc).find { |t| t["name"] == "CheckoutsController#create" }
      assert_equal 0, tx["errors"], "the rescued failure is not a transaction error"
      assert_empty doc["buckets"].flat_map { |b| b["errors"] }
      assert_calls_and_failures 2, 2, doc: doc
    end
  end

  def test_failures_are_counted_for_segments_left_out_of_the_trace_tree
    with_config(max_segments_per_trace: 0) do
      in_job { 3.times { get("/status/500") } }
      assert_calls_and_failures 3, 3
    end
  end

  def test_failures_add_up_across_transactions_in_a_minute
    at = Time.at((Time.now.to_i / 60) * 60 + 1)
    replacing(Time, :now, -> { at }) do
      in_job { 2.times { get("/status/500") }; get("/status/200") }
      in_job { get("/status/200") }
      in_job { get("/status/503") }
    end
    doc = flushed_document
    assert_equal 1, doc["buckets"].size
    assert_calls_and_failures 5, 3, doc: doc
  end

  # --- documentation -------------------------------------------------------

  def test_the_failure_count_is_documented_in_the_protocol
    in_job { get("/status/500") }
    key = failure_key(external_segments(flushed_document))

    protocol = File.read(File.expand_path("../../docs/PROTOCOL.md", __dir__))
    section = protocol[/^\*\*Segment\*\*.*?(?=^\*\*|^###|\z)/m]
    assert section, "PROTOCOL.md has a Segment section"
    assert_includes section, "`#{key}`"
  end

  private

  def in_job(&block)
    RubyAPM.in_transaction("SyncJob", &block)
  end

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

  def with_config(settings)
    before = settings.keys.to_h { |k| [k, RubyAPM.config.public_send(k)] }
    settings.each { |k, v| RubyAPM.config.public_send("#{k}=", v) }
    yield
  ensure
    before.each { |k, v| RubyAPM.config.public_send("#{k}=", v) }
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

  def transactions(doc)
    doc["buckets"].flat_map { |b| b["transactions"] }
  end

  def external_segments(doc)
    transactions(doc).flat_map { |t| t["segments"] }.select { |s| s["name"].start_with?("External/#{HOST}/") }
  end

  def failure_key(segments)
    keys = segments.flat_map(&:keys).uniq - V1_SEGMENT_KEYS
    assert_equal 1, keys.size, "expected one new Segment field for failed calls, got #{keys.inspect} in #{segments.inspect}"
    keys.first
  end

  def assert_calls_and_failures(calls, failures, doc: flushed_document)
    segments = external_segments(doc)
    assert_equal calls, segments.sum { |s| s["count"] }, "calls in #{segments.inspect}"
    key = failure_key(segments)
    assert_equal failures, segments.sum { |s| s[key].to_i }, "failed calls in #{segments.inspect}"
  end
end
