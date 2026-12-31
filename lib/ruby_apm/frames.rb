module RubyAPM
  # An exception's stack as structured frames, innermost first, each marked as
  # the app's own code or not.
  module Frames
    # A deeper stack keeps this many frames, half from each end.
    MAX = 100

    # "path:12:in 'Class#method'" (Ruby 3.4) or "path:12:in `method'"; the
    # "in" part is missing at the top level of hand-written backtraces.
    LINE = /\A(.+?):(\d+)(?::in [`'](.*)')?\z/m

    # Up to the directory of an installed gem: "rack-3.1.0", or "name-<sha>"
    # for gems Bundler checked out from git.
    GEM_PREFIX = %r{\A.*/gems/(?=[^/]+-(?:\d+\.|\h{6,}))}

    module_function

    # Returns [frames, number of frames dropped from the middle].
    def call(error)
      stack = (error.backtrace_locations if error.respond_to?(:backtrace_locations))
      stack ||= parse(error.backtrace) if error.respond_to?(:backtrace)
      stack = Array(stack)

      dropped = [stack.size - MAX, 0].max
      stack = stack.first(MAX / 2) + stack.last(MAX / 2) if dropped.positive?

      root = defined?(Rails.root) && Rails.root ? "#{Rails.root}/" : nil
      [stack.map { |entry| frame(entry, root) }, dropped]
    end

    Parsed = Struct.new(:path, :lineno, :label) do
      def absolute_path = path
    end

    # Lines without a line number are not frames.
    def parse(backtrace)
      Array(backtrace).filter_map do |line|
        match = LINE.match(Redact.utf8(line))
        Parsed.new(match[1], match[2].to_i, match[3]) if match
      end
    end

    # +entry+ is a Thread::Backtrace::Location or a Parsed line.
    def frame(entry, root)
      path = Redact.utf8(entry.absolute_path || entry.path)
      relative = path.delete_prefix(root) if root && path.start_with?(root)
      in_app = !relative.nil? && !relative.start_with?("vendor/") && !path.include?("/gems/")

      { "filename" => filename(path, relative), "lineno" => entry.lineno,
        "function" => entry.label && Redact.utf8(entry.label), "in_app" => in_app }
    end

    def filename(path, relative)
      return path.sub(GEM_PREFIX, "") if path.match?(GEM_PREFIX)

      relative || path.sub(%r{\A.*/gems/}, "")
    end
  end
end
