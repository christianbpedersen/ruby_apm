require "active_support"
require "active_support/parameter_filter"

module RubyAPM
  # The request behind a web error event: what a developer needs to reproduce
  # it. Only these headers are ever read, so credentials and cookies cannot
  # leave the process. Body params are not collected.
  module RequestInfo
    HEADERS = {
      "User-Agent" => "HTTP_USER_AGENT", "Referer" => "HTTP_REFERER", "Accept" => "HTTP_ACCEPT",
      "Accept-Language" => "HTTP_ACCEPT_LANGUAGE", "Content-Type" => "CONTENT_TYPE",
      "Content-Length" => "CONTENT_LENGTH", "Host" => "HTTP_HOST"
    }.freeze

    ENV_KEYS = (HEADERS.values + %w[
      REQUEST_METHOD SCRIPT_NAME PATH_INFO QUERY_STRING SERVER_NAME SERVER_ADDR SERVER_PORT HTTPS rack.url_scheme
      HTTP_FORWARDED HTTP_X_FORWARDED_HOST HTTP_X_FORWARDED_PORT HTTP_X_FORWARDED_PROTO
      HTTP_X_FORWARDED_SCHEME HTTP_X_FORWARDED_SSL
    ]).freeze

    # Used when there is no Rails filter_parameters to follow.
    DEFAULT_FILTERS = %w[password token secret key auth crypt salt otp ssn cvv].freeze
    FILTERED = "[FILTERED]"
    MAX_VALUE = 1_000
    MAX_QUERY = 4_000

    module_function

    # Taken before the app runs, which may rewrite the env: Rails turns it
    # into "GET /500" to render an error page.
    def snapshot(env)
      env.slice(*ENV_KEYS)
    end

    # The event's "request", from the snapshot and what the stack has added to
    # the env since. Returns nil rather than raising: the error still counts.
    def build(snapshot, env)
      require "rack/request"
      filter = parameter_filter(env)
      # A form's PATCH or DELETE arrives as a POST; report what was routed.
      method = if env["rack.methodoverride.original_method"]
                 env["action_dispatch.original_request_method"] || env["REQUEST_METHOD"]
               else
                 snapshot["REQUEST_METHOD"]
               end
      headers = HEADERS.filter_map do |name, key|
        value = snapshot[key].to_s
        next if value.empty?

        value = referer(value, filter) if name == "Referer"
        [name, clean(value)]
      end.to_h
      id = env["action_dispatch.request_id"] || env["HTTP_X_REQUEST_ID"]

      { "method" => clean(method), "url" => url(snapshot),
        "query" => query(snapshot["QUERY_STRING"], filter), "headers" => headers,
        "request_id" => id && clean(id) }
    rescue StandardError, LoadError => e
      RubyAPM.config.logger&.warn("[RubyAPM] could not capture the request: #{e.class}")
      nil
    end

    def url(snapshot)
      base = ::Rack::Request.new(snapshot).base_url
      clean(base) + Redact.utf8(Redact.path("#{snapshot['SCRIPT_NAME']}#{snapshot['PATH_INFO']}"))
    end

    def parameter_filter(env)
      filters = env["action_dispatch.parameter_filter"]
      filters ||= ::Rails.application&.config&.filter_parameters if defined?(::Rails.application)
      ActiveSupport::ParameterFilter.new(filters || DEFAULT_FILTERS)
    end

    # The query string with sensitive values replaced. It is filtered pair by
    # pair, so order and repeats survive and a query that Rack cannot nest
    # (x=1&x[y]=2) is still filtered.
    def query(raw, filter)
      hiding = false
      parts = raw.to_s.byteslice(0, MAX_QUERY).split(/([&;])/)
      parts.map do |part|
        # Some parsers split on ";" and others keep it in the value, so what
        # follows a filtered value up to the next "&" is hidden with it.
        next (hiding = false) || part if part == "&"
        next "" if hiding
        next part if part == ";"

        filtered = filter_pair(part, filter)
        hiding = filtered != part
        Redact.utf8(filtered)
      end.join
    end

    # Matched as Rails would: nested under its parsed keys, so that filters
    # such as /\Acode\z/ or "user.name" apply to user[code] and user[name].
    def filter_pair(pair, filter)
      name, value = pair.split("=", 2)
      return pair if value.nil? || value.empty?

      params = scrub(::Rack::Utils.parse_nested_query(pair))
      # Parsed twice: filter procs change the values they are given.
      filtered = filter.filter(scrub(::Rack::Utils.parse_nested_query(pair)))
      return pair if filtered == params

      leaf = filtered
      leaf = leaf.is_a?(Hash) ? leaf.values.first : leaf.first while leaf.is_a?(Hash) || leaf.is_a?(Array)
      "#{name}=#{leaf}"
    rescue StandardError
      "#{name}=#{FILTERED}" # what cannot be read cannot be shown to be safe
    end

    def scrub(value)
      case value
      when Hash then value.to_h { |k, v| [Redact.utf8(k), scrub(v)] }
      when Array then value.map { |v| scrub(v) }
      when String then Redact.utf8(value)
      else value
      end
    end

    # The referring page is often one of the app's own, with the same secrets
    # in its path and query as any other URL.
    def referer(value, filter)
      base, query_string = Redact.utf8(value).split("#", 2).first.to_s.split("?", 2)
      origin, path = base.to_s.match(%r{\A([a-z][a-z0-9+.\-]*://[^/]*)?(.*)\z}mi).captures
      out = "#{origin&.sub(%r{//.*@}, '//')}#{Redact.path(path)}"
      query_string ? "#{out}?#{query(query_string, filter)}" : out
    end

    def clean(value)
      Redact.utf8(value.to_s.byteslice(0, MAX_VALUE))
    end
  end
end
