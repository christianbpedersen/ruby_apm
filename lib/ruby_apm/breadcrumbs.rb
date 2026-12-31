module RubyAPM
  # The trail of what a transaction did, kept so an error event can show what
  # led to it. A fixed-size buffer: a long job holds no more than a short one.
  class Breadcrumbs
    LIMIT = 50
    MAX_MESSAGE = 2_000 # the obfuscated SQL's own limit
    MAX_LABEL = 100
    # Bounds on one breadcrumb's data: values in all, characters per string,
    # characters in all.
    MAX_DATA_VALUES = 50
    MAX_DATA_STRING = 500
    MAX_DATA_CHARS = 2_000

    Crumb = Struct.new(:ts, :category, :message, :level, :data) do
      def to_wire
        wire = { "ts" => ts.round(3), "category" => category, "message" => message, "level" => level }
        wire["data"] = data if data
        wire
      end
    end

    def initialize
      @crumbs = []
    end

    # +data+ must already be safe to serialize (see .clean_data).
    def add(category, message, level, data)
      @crumbs.shift if @crumbs.size >= LIMIT
      @crumbs << Crumb.new(Time.now.to_f, category, message, level, data)
    end

    # The breadcrumbs so far, oldest first; later ones do not change it.
    def snapshot
      @crumbs.dup
    end

    class << self
      def clean_text(value, max)
        Redact.utf8(value.to_s[0, max])
      end

      # A copy of caller-supplied data holding only what MessagePack and the
      # server accept, bounded in size. Other objects become their string form.
      def clean_data(data)
        return nil if data.nil?

        data = { "value" => data } unless data.is_a?(Hash)
        clean = clean_value(data, [MAX_DATA_VALUES, MAX_DATA_CHARS])
        clean unless clean.empty?
      end

      private

      # +budget+ is [values left, characters left], shared by the whole tree,
      # which also ends the walk of a structure that contains itself.
      def clean_value(value, budget)
        case value
        when nil, true, false then value
        when Integer then value.bit_length < 64 ? value : clean_string(value, budget)
        when Float then value.finite? ? value : clean_string(value, budget)
        when Hash
          value.each_with_object({}) do |(key, v), out|
            break out unless take(budget)

            out[clean_string(key, budget)] = clean_value(v, budget)
          end
        when Array
          value.each_with_object([]) do |v, out|
            break out unless take(budget)

            out << clean_value(v, budget)
          end
        else clean_string(value, budget)
        end
      end

      def take(budget)
        return false if budget[0] <= 0

        budget[0] -= 1
      end

      def clean_string(value, budget)
        text = clean_text(value, [MAX_DATA_STRING, budget[1]].min)
        budget[1] -= text.length
        text
      rescue StandardError
        value.class.name.to_s
      end
    end
  end
end
