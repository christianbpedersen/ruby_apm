module RubyAPM
  # Runs config.before_send over one error event.
  module BeforeSend
    RUNNING = :__ruby_apm_before_send
    MAX_DEPTH = 10

    module_function

    # Returns the event to ship, or nil to ship none.
    def call(config, event, exception)
      hook = config.before_send
      return event unless hook
      # An error reported by the hook itself is counted, but sends no event:
      # running the hook on it could recurse without end.
      return nil if Thread.current[RUNNING]

      begin
        Thread.current[RUNNING] = true
        # The hook gets a copy, so changes made before it raises are discarded.
        result = hook.call(copy(event), exception)
        case result
        when nil then nil
        when Hash then wire(result)
        else
          warn(config, "before_send returned #{result.class}, not a Hash or nil; event dropped")
          nil
        end
      rescue StandardError, ScriptError, SystemStackError => e
        # Class only: the hook's error message may quote the data it was scrubbing.
        warn(config, "before_send raised #{e.class}; event sent unchanged")
        event
      ensure
        Thread.current[RUNNING] = nil
      end
    end

    def copy(event)
      event.transform_values do |value|
        case value
        when String then value.dup
        when Array then value.map(&:dup)
        else value
        end
      end
    end

    # One value MessagePack cannot encode would fail every flush that carries
    # it, so anything else the hook put in is sent as its string form.
    def wire(value, depth = 0)
      case value
      when nil, true, false, Float then value
      when Integer then value.bit_length < 64 ? value : value.to_s
      when String then Redact.utf8(value)
      when Hash then depth < MAX_DEPTH ? value.to_h { |k, v| [Redact.utf8(k), wire(v, depth + 1)] } : nil
      when Array then depth < MAX_DEPTH ? value.map { |v| wire(v, depth + 1) } : nil
      else Redact.utf8(value)
      end
    end

    def warn(config, message)
      config.logger&.warn("[RubyAPM] #{message}")
    end
  end
end
