require "securerandom"

module RubyAPM
  # Folds finished transactions into per-minute buckets. The hot path holds the
  # mutex only while merging a handful of hashes; the reporter swaps the whole
  # state out in O(1) and serializes it without the lock.
  class Aggregator
    OVERFLOW_NAME = "Other/overflow"
    MAX_ERROR_GROUPS = 500
    MAX_BACKTRACE_LINES = 30
    # With config.max_error_events_per_flush, bounds memory and document size
    # during an error storm. Occurrences past either cap are still counted in
    # the errors rows, but send no event of their own.
    MAX_EVENTS_PER_GROUP = 10

    class TxStat
      attr_reader :count, :total, :min, :max, :sumsq, :errors, :apdex, :hist, :breakdown, :segments,
                  :queue_time, :segment_total

      def initialize
        @count = 0
        @total = 0.0
        @min = Float::INFINITY
        @max = 0.0
        @sumsq = 0.0
        @errors = 0
        @apdex = [0, 0, 0]
        @hist = Array.new(Histogram::SIZE, 0)
        @breakdown = Hash.new(0.0)
        @segments = {}
        @queue_time = 0.0
      end

      def add(txn, apdex_t)
        d = txn.duration
        @count += 1
        @total += d
        @sumsq += d * d
        @min = d if d < @min
        @max = d if d > @max
        @hist[Histogram.index(d)] += 1
        @queue_time += txn.queue_time.to_f

        if txn.error?
          @errors += 1
          @apdex[2] += 1
        elsif d <= apdex_t
          @apdex[0] += 1
        elsif d <= apdex_t * 4
          @apdex[1] += 1
        else
          @apdex[2] += 1
        end

        txn.breakdown.each { |cat, ms| @breakdown[cat] += ms }
        txn.segments.each do |name, s|
          agg = (@segments[name] ||= [s.category, 0, 0.0, 0.0, Float::INFINITY, 0.0, 0, 0])
          agg[1] += s.count
          agg[2] += s.total
          agg[3] += s.exclusive
          agg[4] = s.min if s.min < agg[4]
          agg[5] = s.max if s.max > agg[5]
          agg[6] += 1 # transactions that touched this segment
          agg[7] += s.failed
        end
      end

      def to_wire(type, name)
        {
          "type" => type.to_s, "name" => name, "count" => @count, "total" => @total.round(3),
          "min" => @min.round(3), "max" => @max.round(3), "sumsq" => @sumsq.round(3), "errors" => @errors,
          "apdex" => @apdex, "hist" => sparse(@hist), "queue" => @queue_time.round(3),
          "breakdown" => @breakdown.transform_keys(&:to_s).transform_values { |v| v.round(3) },
          "segments" => @segments.map do |seg_name, (cat, count, total, excl, min, max, txns, failed)|
            wire = { "name" => seg_name, "cat" => cat.to_s, "count" => count, "total" => total.round(3),
                     "excl" => excl.round(3), "min" => min.round(3), "max" => max.round(3), "txns" => txns }
            wire["failed"] = failed if cat == :external
            wire
          end
        }
      end

      private

      def sparse(hist)
        out = {}
        hist.each_with_index { |c, i| out[i] = c if c.positive? }
        out
      end
    end

    class SqlAgg
      attr_accessor :statement, :count, :total, :min, :max, :max_per_tx, :location, :tx_count, :hist, :slow

      def initialize(statement)
        @statement = statement
        @count = 0
        @tx_count = 0
        @total = 0.0
        @min = Float::INFINITY
        @max = 0.0
        @max_per_tx = 0
        @hist = Hash.new(0)
        @slow = 0
      end

      def add(stat)
        @count += stat.count
        @tx_count += 1
        @total += stat.total
        @max = stat.max if stat.max > @max
        @min = stat.min if stat.min < @min
        @max_per_tx = stat.count if stat.count > @max_per_tx
        @location ||= stat.location
        @slow += stat.slow
        stat.hist.each { |i, c| @hist[i] += c }
      end

      def to_wire(type, tx_name)
        s = @statement
        { "tx_type" => type.to_s, "tx" => tx_name, "key" => s.key, "sql" => s.sql, "op" => s.operation, "table" => s.table,
          "count" => @count, "txns" => @tx_count, "total" => @total.round(3), "min" => @min.round(3),
          "max" => @max.round(3), "max_per_tx" => @max_per_tx, "location" => @location,
          "hist" => @hist, "slow" => @slow }
      end
    end

    Bucket = Struct.new(:transactions, :sql, :errors, :events)

    # The group the server files an error under: class, message with the numbers
    # taken out, and first frame.
    def self.error_group(klass, message, backtrace)
      [klass, message.gsub(/\b0x\h+\b/, "0x?").gsub(/\d+/, "?")[0, 300], Array(backtrace).first]
    end

    # Applies the per-flush caps across all the minutes of one document: buckets
    # kept from a failed POST were each capped within their own flush.
    def self.cap_events(wire_buckets, max)
      total = 0
      per_group = Hash.new(0)
      wire_buckets.each do |bucket|
        groups = bucket["errors"].to_h do |row|
          [row.values_at("tx_type", "tx", "class", "message"), error_group(row["class"], row["message"], row["backtrace"])]
        end
        bucket["events"] = bucket["events"].select do |event|
          group = groups[event.values_at("tx_type", "tx", "class", "message")]
          next false if total >= max || per_group[group] >= MAX_EVENTS_PER_GROUP

          per_group[group] += 1
          total += 1
        end
      end
    end

    def initialize(config)
      @config = config
      @mutex = Mutex.new
      reset!
    end

    def record(txn)
      return if txn.ignored || txn.name.nil?

      minute = (txn.started_at / 60).floor * 60
      trace = trace_candidate(txn)

      @mutex.synchronize do
        bucket = (@buckets[minute] ||= Bucket.new({}, {}, {}, []))
        # While the server is unreachable nothing drains; keep memory bounded.
        @buckets.delete(@buckets.keys.min) while @buckets.size > MAX_BUCKETS
        age_out_names!
        name = txn.name.to_s[0, MAX_NAME_LENGTH]
        key = [txn.type, name]
        unless bucket.transactions.key?(key) || @names.include?(key)
          if @names.size >= @config.max_transaction_names
            name = OVERFLOW_NAME
            key = [txn.type, name]
          else
            @names << key
          end
        end
        (bucket.transactions[key] ||= TxStat.new).add(txn, @config.apdex_t)

        txn.sql.each_value do |stat|
          sql_key = [txn.type, name, stat.statement.key]
          agg = bucket.sql[sql_key]
          unless agg
            next if bucket.sql.size >= @config.max_sql_statements
            agg = bucket.sql[sql_key] = SqlAgg.new(stat.statement)
          end
          agg.add(stat)
        end

        record_error(bucket, txn, name, txn.error, mechanism: txn.error_mechanism) if txn.error
        txn.handled_errors.each do |e|
          record_error(bucket, txn, name, e, mechanism: txn.handled_mechanism(e), handled: true) unless e.equal?(txn.error)
        end

        add_trace(trace) if trace
        txn.slow_queries.each { |q| add_slow_query(q.merge(tx_type: txn.type.to_s, tx: name, uri: txn.uri)) }
      end
    end

    # Returns everything recorded so far and starts fresh.
    def drain
      @mutex.synchronize do
        buckets = @buckets
        traces = select_traces
        @drained_slow_queries = @slow_queries
        reset!
        [buckets, traces]
      end
    end

    # Puts undelivered data back so the next flush retries it, keeping at most
    # +max_minutes+ of history to bound memory while the server is down.
    def restore(payload_buckets, max_minutes: 10)
      @mutex.synchronize do
        @pending = (payload_buckets + @pending).last(max_minutes)
      end
    end

    # Slow query samples taken by the last #drain.
    def take_slow_queries
      @mutex.synchronize do
        q = @drained_slow_queries || []
        @drained_slow_queries = nil
        q
      end
    end

    def take_pending
      @mutex.synchronize do
        pending = @pending
        @pending = []
        pending
      end
    end

    def empty?
      @mutex.synchronize { @buckets.empty? && @traces.empty? && @failed_traces.empty? && @pending.empty? }
    end

    def reset!
      @buckets = {}
      @traces = []
      @failed_traces = []
      @slow_queries = []
      # Events kept since the last drain, per group and in total.
      @event_counts = Hash.new(0)
      @event_total = 0
      @names ||= Set.new
      @names_since ||= Time.now.to_f
      @pending ||= []
    end

    MAX_BUCKETS = 30
    MAX_NAME_LENGTH = 255
    NAMES_WINDOW = 3_600

    # The distinct-name cap protects against unbounded cardinality, but must
    # not hold forever: a burst of junk names (e.g. attacker-chosen GraphQL
    # operation names) would otherwise push every later name into overflow.
    def age_out_names!
      now = Time.now.to_f
      return if now - @names_since < NAMES_WINDOW

      @names = Set.new
      @names_since = now
    end

    private

    def trace_candidate(txn)
      return nil if txn.duration < @config.trace_threshold && !txn.error
      {
        "tx_type" => txn.type.to_s, "tx" => txn.name, "ts" => txn.started_at.round(3), "duration" => txn.duration.round(3),
        "uri" => txn.uri, "status" => txn.status, "error" => txn.error && error_class(txn.error),
        "segments" => txn.segment_count, "breakdown" => txn.breakdown.transform_keys(&:to_s).transform_values { |v| v.round(3) },
        "tree" => txn.trace_wire,
        "attributes" => txn.attributes.merge("gc_ms" => txn.gc_ms&.round(2), "allocations" => txn.allocations).compact
      }
    end

    # Successful and failed requests are kept apart, so that neither can push
    # the other out: one slowest trace per transaction name, and for failures
    # per error class too. #select_traces shares the flush's slots between them.
    def add_trace(trace)
      pool = trace["error"] ? @failed_traces : @traces
      same = pool.index { |t| t["tx"] == trace["tx"] && t["tx_type"] == trace["tx_type"] && t["error"] == trace["error"] }
      if same
        pool[same] = trace if pool[same]["duration"] < trace["duration"]
      elsif pool.size < @config.max_traces_per_flush
        pool << trace
      else
        fastest = pool.each_with_index.min_by { |t, _| t["duration"] }
        pool[fastest[1]] = trace if fastest && fastest[0]["duration"] < trace["duration"]
      end
    end

    # Failed requests get up to half the slots (rounded down) ahead of
    # successful ones, however fast they were. Slots one side leaves unused go
    # to the other. Within each side the slowest win.
    def select_traces
      limit = @config.max_traces_per_flush
      successful = @traces.max_by(limit - [@failed_traces.size, limit / 2].min) { |t| t["duration"] }
      successful + @failed_traces.max_by(limit - successful.size) { |t| t["duration"] }
    end

    def add_slow_query(sample)
      if @slow_queries.size < @config.max_slow_queries_per_flush
        @slow_queries << sample
      else
        i = @slow_queries.each_with_index.min_by { |q, _| q[:duration] }[1]
        @slow_queries[i] = sample if @slow_queries[i][:duration] < sample[:duration]
      end
    end

    UNATTRIBUTED = "Background/unattributed"

    # An error reported outside any request or job (a thread, a rake task
    # without in_transaction): kept as an error group of its own.
    def record_unattributed_error(error, mechanism)
      at = Time.now.to_f
      minute = (at / 60).floor * 60
      @mutex.synchronize do
        bucket = (@buckets[minute] ||= Bucket.new({}, {}, {}, []))
        write_error(bucket, :job, UNATTRIBUTED, error, uri: nil, at: at, occurred_at: at, handled: true,
                                                                  mechanism: mechanism)
      end
    end
    public :record_unattributed_error

    def record_error(bucket, txn, name, error, mechanism:, handled: false)
      write_error(bucket, txn.type, name, error, uri: txn.uri, at: txn.started_at,
                                                  occurred_at: txn.error_time(error), handled: handled,
                                                  mechanism: mechanism)
    end

    # Counts the occurrence in its errors row and records it as an event.
    def write_error(bucket, type, name, error, uri:, at:, occurred_at:, handled:, mechanism:)
      name = Redact.utf8(name)
      klass = Redact.utf8(error_class(error))
      message = Redact.utf8(Redact.error_message(error, @config))
      key = [type, name, klass, message]
      entry = bucket.errors[key]
      return if !entry && bucket.errors.size >= MAX_ERROR_GROUPS

      backtrace = error_backtrace(error) unless entry
      uri = uri && Redact.utf8(uri)
      entry ||= bucket.errors[key] = { "tx_type" => type.to_s, "tx" => name, "class" => klass, "message" => message,
                                       "backtrace" => backtrace, "count" => 0, "uri" => uri, "handled" => true }
      entry["count"] += 1
      entry["handled"] &&= handled # unhandled if any occurrence failed its transaction
      entry["last_at"] = at.round(3)

      return if @event_total >= @config.max_error_events_per_flush

      group = self.class.error_group(klass, message, entry["backtrace"])
      return if @event_counts[group] >= MAX_EVENTS_PER_GROUP

      @event_counts[group] += 1
      @event_total += 1
      backtrace ||= error_backtrace(error)

      # The id is assigned once, so a re-sent bucket carries the same events.
      bucket.events << { "id" => SecureRandom.hex(16), "ts" => occurred_at.round(3), "tx_type" => type.to_s, "tx" => name,
                         "class" => klass, "message" => message, "backtrace" => backtrace, "handled" => handled,
                         "mechanism" => mechanism, "uri" => uri }
    end

    def error_backtrace(error)
      return [] unless error.respond_to?(:backtrace)

      self.class.trim_backtrace(error.backtrace).map { |line| Redact.utf8(line) }
    end

    BACKTRACE_HEAD = 8

    # The top frames, then the app's own frames. Deep library stacks (Arel,
    # GraphQL) would otherwise fill the limit before reaching the app code
    # that caused the error.
    def self.trim_backtrace(backtrace)
      lines = Array(backtrace)
      return lines if lines.size <= MAX_BACKTRACE_LINES

      head = lines.first(BACKTRACE_HEAD)
      own = lines.drop(BACKTRACE_HEAD).reject { |l| l.include?("/gems/") || l.include?("/vendor/") || l.start_with?("<internal:") }
      omitted = lines.size - head.size - own.size
      (head + (omitted.positive? ? ["… #{omitted} library frames omitted"] : []) + own).first(MAX_BACKTRACE_LINES)
    end

    def error_class(error)
      error.is_a?(Exception) ? error.class.name : error.to_s
    end
  end
end
