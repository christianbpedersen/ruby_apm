require_relative "../test_helper"
require "fileutils"
require "json"
require "msgpack"
require "pathname"
require "stringio"
require "tmpdir"
require "zlib"

# Error events carry structured "frames". These tests read the documents the
# reporter would POST. Frames come from real files: an app under a stand-in
# Rails.root, gems inside and outside it, and vendored code.
class ErrorFramesAcceptanceTest < RubyAPMTest
  class OrderFailed < StandardError; end

  BASE = File.realpath(Dir.mktmpdir("ruby_apm_frames"))
  Minitest.after_run { FileUtils.remove_entry(BASE) }
  ROOT = File.join(BASE, "shop")

  # Each fixture is [path, method name]. The method calls the next one on line 3.
  APP_MODEL = ["#{ROOT}/app/models/order.rb", "total"].freeze
  APP_LIB = ["#{ROOT}/lib/pricing.rb", "price"].freeze
  APP_VENDOR_NAMED = ["#{ROOT}/app/models/vendor.rb", "supplier"].freeze
  VENDORED = ["#{ROOT}/vendor/legacy/tax.rb", "tax"].freeze
  VENDORED_GEM = ["#{ROOT}/vendor/bundle/ruby/3.3.0/gems/bundled-2.0.1/lib/bundled.rb", "bundled"].freeze
  SYSTEM_GEM = ["#{BASE}/ruby/3.3.0/gems/fakegem-1.2.3/lib/fakegem/runner.rb", "run"].freeze
  GIT_GEM = ["#{BASE}/ruby/3.3.0/bundler/gems/gitgem-abc123/lib/gitgem.rb", "fetch"].freeze
  LOCAL_GEM = ["#{ROOT}/gems/local/lib/local.rb", "local"].freeze
  SIBLING = ["#{ROOT}-tools/app/tool.rb", "tool"].freeze

  FIXTURES = [APP_MODEL, APP_LIB, APP_VENDOR_NAMED, VENDORED, VENDORED_GEM, SYSTEM_GEM, GIT_GEM, LOCAL_GEM,
              SIBLING].freeze

  FIXTURES.each do |path, name|
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "module ErrorFramesFixture\n  def self.#{name}(nxt)\n    nxt.call\n  end\nend\n")
    load path
  end

  def setup
    super
    refute defined?(::Rails), "this test provides its own Rails.root"
    rails = Module.new
    root = Pathname.new(ROOT)
    rails.define_singleton_method(:root) { root }
    Object.const_set(:Rails, rails)

    @reporter = RubyAPM::Reporter.new(RubyAPM.config, RubyAPM.aggregator)
    @bodies = []
    bodies = @bodies
    @reporter.define_singleton_method(:post) do |body|
      bodies << body
      true
    end
  end

  def teardown
    Object.send(:remove_const, :Rails) if defined?(::Rails)
  end

  # --- helpers ---------------------------------------------------------------

  def sent_event
    @reporter.flush
    refute_empty @bodies, "the agent sent nothing"
    doc = MessagePack.unpack(Zlib::GzipReader.new(StringIO.new(@bodies.last)).read)
    events = doc["buckets"].flat_map { |b| b["events"] || [] }
    assert_equal 1, events.size
    events.first
  end

  def frames_of(event)
    assert_kind_of Array, event["frames"], "the event has no frames: #{event.keys}"
    event["frames"]
  end

  # Calls through +fixtures+, the first outermost, and raises at the bottom.
  def raised_through(*fixtures)
    bottom = -> { raise OrderFailed, "boom" }
    chain = fixtures.reverse.reduce(bottom) do |nxt, (_, name)|
      -> { ErrorFramesFixture.public_send(name, nxt) }
    end
    chain.call
  rescue OrderFailed => e
    e
  end

  def frames_through(*fixtures)
    RubyAPM.capture_exception(raised_through(*fixtures))
    frames_of(sent_event)
  end

  # The frame of the fixture's own method.
  def frame_of(frames, fixture)
    path, name = fixture
    found = frames.select { |f| f["filename"].to_s.end_with?(File.basename(path)) && f["function"].to_s.end_with?(name) }
    assert_equal 1, found.size, "one frame for #{path}: #{frames}"
    found.first
  end

  # An exception whose backtrace was set by hand has no backtrace_locations.
  def with_backtrace(lines)
    error = OrderFailed.new("by hand")
    error.set_backtrace(lines)
    assert_nil error.backtrace_locations
    error
  end

  def frames_from(lines)
    RubyAPM.capture_exception(with_backtrace(lines))
    frames_of(sent_event)
  end

  def numbered_lines(count)
    (1..count).map { |i| "#{ROOT}/app/models/deep.rb:#{10_000 + i}:in `level'" }
  end

  # Whether the event, outside its frames and string backtrace, states +number+.
  def states_number?(node, number)
    case node
    when Hash then node.except("frames", "backtrace", "id", "ts").values.any? { |v| states_number?(v, number) }
    when Array then node.any? { |v| states_number?(v, number) }
    when Integer then node == number
    when String then node.match?(/(?<!\d)#{number}(?!\d)/)
    else false
    end
  end

  # --- shape -----------------------------------------------------------------

  def test_frames_are_innermost_first_with_filename_lineno_function_and_in_app
    line = __LINE__ + 1
    frames = frames_through(APP_MODEL, APP_LIB)

    frames.each do |f|
      assert_equal %w[filename function in_app lineno], f.keys.sort
      assert_kind_of String, f["filename"]
      assert_kind_of Integer, f["lineno"]
      assert_includes [true, false], f["in_app"]
    end

    assert frames.first["filename"].end_with?("error_frames_test.rb"), "innermost is the raise: #{frames.first}"
    inner = frames.index(frame_of(frames, APP_LIB))
    outer = frames.index(frame_of(frames, APP_MODEL))
    assert_operator inner, :<, outer, "the callee comes before its caller"
    caller_at = frames.index { |f| f["lineno"] == line && f["filename"].end_with?("error_frames_test.rb") }
    assert caller_at, "the frame that started the chain is there"
    assert_operator outer, :<, caller_at

    model = frame_of(frames, APP_MODEL)
    assert_equal "app/models/order.rb", model["filename"]
    assert_equal 3, model["lineno"]
    assert_match(/(\A|[#.])total\z/, model["function"])
    assert_equal "lib/pricing.rb", frame_of(frames, APP_LIB)["filename"]
  end

  def test_a_failed_request_sends_frames
    app = lambda do |_|
      RubyAPM.set_transaction_name("Orders#create")
      ErrorFramesFixture.total(-> { raise OrderFailed, "card declined" })
    end
    assert_raises(OrderFailed) { run_request(app) }

    model = frame_of(frames_of(sent_event), APP_MODEL)
    assert_equal ["app/models/order.rb", 3, true], model.values_at("filename", "lineno", "in_app")
  end

  # --- filename and in_app ---------------------------------------------------

  def test_files_under_rails_root_are_in_app
    frames = frames_through(APP_MODEL, APP_LIB, APP_VENDOR_NAMED)

    [APP_MODEL, APP_LIB, APP_VENDOR_NAMED].each do |fixture|
      frame = frame_of(frames, fixture)
      assert_equal true, frame["in_app"], frame.inspect
      assert_equal fixture.first.delete_prefix("#{ROOT}/"), frame["filename"]
    end
  end

  def test_gem_filenames_start_at_the_gem_directory_and_are_not_in_app
    frames = frames_through(APP_MODEL, SYSTEM_GEM, GIT_GEM, VENDORED_GEM)

    { SYSTEM_GEM => "fakegem-1.2.3/lib/fakegem/runner.rb",
      GIT_GEM => "gitgem-abc123/lib/gitgem.rb",
      VENDORED_GEM => "bundled-2.0.1/lib/bundled.rb" }.each do |fixture, filename|
      frame = frame_of(frames, fixture)
      assert_equal filename, frame["filename"]
      assert_equal false, frame["in_app"], frame.inspect
    end
  end

  def test_vendor_gems_paths_and_files_outside_rails_root_are_not_in_app
    frames = frames_through(VENDORED, LOCAL_GEM, SIBLING)

    [VENDORED, LOCAL_GEM, SIBLING].each do |fixture|
      assert_equal false, frame_of(frames, fixture)["in_app"], fixture.first
    end
    assert_equal "vendor/legacy/tax.rb", frame_of(frames, VENDORED)["filename"]
    tests = frames.select { |f| f["filename"].end_with?("error_frames_test.rb") }
    refute_empty tests
    assert_equal [false], tests.map { |f| f["in_app"] }.uniq, "the test file is outside the stand-in Rails.root"
  end

  # --- backtraces set by hand ------------------------------------------------

  def test_a_hand_set_backtrace_in_the_old_format_gets_frames
    frames = frames_from([
      "#{ROOT}/app/models/order.rb:12:in `total'",
      "/usr/lib/ruby/gems/3.3.0/gems/rack-3.1.0/lib/rack/head.rb:15:in `call'",
      "#{ROOT}/vendor/legacy/tax.rb:7:in `tax'",
      "#{ROOT}/config/routes.rb:3"
    ])

    assert_equal ["app/models/order.rb", "rack-3.1.0/lib/rack/head.rb", "vendor/legacy/tax.rb", "config/routes.rb"],
                 frames.map { |f| f["filename"] }
    assert_equal [12, 15, 7, 3], frames.map { |f| f["lineno"] }
    assert_equal ["total", "call", "tax"], frames.first(3).map { |f| f["function"] }
    assert_equal [true, false, false, true], frames.map { |f| f["in_app"] }
  end

  def test_a_hand_set_backtrace_in_the_ruby_3_4_format_gets_frames
    frames = frames_from([
      "#{ROOT}/app/models/order.rb:12:in 'Order#total'",
      "/usr/lib/ruby/gems/3.4.0/gems/activesupport-8.0.0/lib/active_support/callbacks.rb:99:in 'block in ActiveSupport::Callbacks#run_callbacks'",
      "#{ROOT}/lib/pricing.rb:4:in 'Pricing.price'"
    ])

    assert_equal ["app/models/order.rb", "activesupport-8.0.0/lib/active_support/callbacks.rb", "lib/pricing.rb"],
                 frames.map { |f| f["filename"] }
    assert_equal [12, 99, 4], frames.map { |f| f["lineno"] }
    assert_equal [true, false, true], frames.map { |f| f["in_app"] }
    assert_match(/\A(Order#)?total\z/, frames[0]["function"])
    assert_match(/\Ablock in (ActiveSupport::Callbacks#)?run_callbacks\z/, frames[1]["function"])
    assert_match(/\A(Pricing\.)?price\z/, frames[2]["function"])
  end

  # --- the 100 frame limit ---------------------------------------------------

  def test_100_frames_are_all_kept
    frames = frames_from(numbered_lines(100))

    assert_equal (10_001..10_100).to_a, frames.map { |f| f["lineno"] }
  end

  def test_over_100_frames_keeps_the_innermost_and_outermost_50_and_says_how_many_were_dropped
    RubyAPM.capture_exception(with_backtrace(numbered_lines(337)))
    event = sent_event
    frames = frames_of(event)

    assert_equal (10_001..10_050).to_a + (10_288..10_337).to_a, frames.map { |f| f["lineno"] }
    assert states_number?(event, 237), "the event says 237 frames were dropped: #{event.except('frames', 'backtrace')}"
  end

  def test_a_deep_raised_stack_keeps_both_ends
    deep = nil
    deep = ->(n) { n.zero? ? raise(OrderFailed, "deep") : deep.call(n - 1) }
    error = assert_raises(OrderFailed) { ErrorFramesFixture.total(-> { deep.call(150) }) }
    total = error.backtrace_locations.size
    assert_operator total, :>, 150
    RubyAPM.capture_exception(error)
    event = sent_event
    frames = frames_of(event)

    assert_equal 100, frames.size
    linenos = error.backtrace_locations.map(&:lineno)
    assert_equal linenos.first(50) + linenos.last(50), frames.map { |f| f["lineno"] }
    assert states_number?(event, total - 100), "the event says #{total - 100} frames were dropped"
  end
end
