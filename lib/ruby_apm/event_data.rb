module RubyAPM
  # What the app says about a transaction, shipped on its error events: tags,
  # custom contexts and the transaction's attributes (as "extra"). Everything is
  # reduced to types MessagePack and the server can take, so that one odd value
  # cannot fail a flush.
  module EventData
    MAX_TAGS = 50
    MAX_TAG_KEY = 32
    MAX_TAG_VALUE = 200
    MAX_CONTEXT_BYTES = 8 * 1024
    MAX_CONTEXT_DEPTH = 50
    TRUNCATED = { "truncated" => true }.freeze
    # The integers MessagePack can carry.
    INTEGERS = (-(2**63)..(2**64 - 1))

    module_function

    def add_tags(tags, additions)
      additions.each do |key, value|
        key = Redact.utf8(key)[0, MAX_TAG_KEY]
        next unless tags.key?(key) || tags.size < MAX_TAGS

        tags[key] = Redact.utf8(value)[0, MAX_TAG_VALUE]
      end
    end

    # A JSON-safe copy of +value+, taken now so later changes to the original do
    # not show; TRUNCATED when it is over 8 KB of JSON or cannot be serialized.
    def context(value)
      catch(:too_big) do
        copy = json_copy(value, [MAX_CONTEXT_BYTES], 0)
        JSON.generate(copy, max_nesting: false).bytesize > MAX_CONTEXT_BYTES ? TRUNCATED : copy
      end || TRUNCATED
    rescue StandardError, SystemStackError
      TRUNCATED
    end

    # The keys an event carries for +txn+; empty ones are left out. Symbol
    # attribute keys are the agent's own bookkeeping.
    def of(txn)
      extra = txn.attributes.reject { |key, _| key.is_a?(Symbol) }
                 .to_h { |key, value| [Redact.utf8(key), scalar(value)] }
      { "tags" => txn.tags, "contexts" => txn.contexts, "extra" => extra }.reject { |_, v| v.empty? }
    end

    def scalar(value)
      case value
      when nil, true, false then value
      when Integer then INTEGERS.cover?(value) ? value : value.to_s
      when Float then value.finite? ? value : value.to_s
      else Redact.utf8(value)
      end
    end

    # +budget+ is spent on every node and string byte, each of which takes at
    # least a byte of JSON, so huge and self-referencing values stop early.
    def json_copy(value, budget, depth)
      spend(budget, 1)
      throw :too_big if depth > MAX_CONTEXT_DEPTH

      case value
      when Hash
        value.to_h do |k, v|
          key = Redact.utf8(k)
          spend(budget, key.bytesize)
          [key, json_copy(v, budget, depth + 1)]
        end
      when Array then value.map { |v| json_copy(v, budget, depth + 1) }
      when String, Symbol, nil, true, false, Numeric
        copy = scalar(value.is_a?(Numeric) && !value.is_a?(Integer) && !value.is_a?(Float) ? value.to_s : value)
        spend(budget, copy.bytesize) if copy.is_a?(String)
        copy
      else
        json_copy(value.respond_to?(:as_json) ? value.as_json : value.to_s, budget, depth + 1)
      end
    end

    def spend(budget, bytes)
      budget[0] -= bytes
      throw :too_big if budget[0].negative?
    end
  end
end
