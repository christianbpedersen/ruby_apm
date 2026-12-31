# ruby_apm

The RubyAPM agent for Rails: measures where each request and job spends its
time (controller Ruby, views, ActiveRecord, the database, GraphQL resolvers,
external APIs, cache, jobs, your own classes), aggregates it in-process per
minute, and ships a compact gzipped MessagePack batch to a RubyAPM server
every 10 seconds. Nothing is sent per request, and SQL literals never leave
the process.

```ruby
gem "ruby_apm", git: "https://github.com/christianbpedersen/ruby_apm.git", tag: "v0.2.3"

# config/initializers/ruby_apm.rb
RubyAPM.configure do |c|
  c.app_name = "MyApp"
  c.api_key  = ENV["RUBY_APM_API_KEY"]     # reporting is off without a key
  c.endpoint = ENV["RUBY_APM_ENDPOINT"]    # your RubyAPM server, e.g. https://apm.example.com
end
```

The wire format between agent and server is documented in
[docs/PROTOCOL.md](docs/PROTOCOL.md).

## API

```ruby
RubyAPM.trace("Custom/Checkout/fraud check") { ... }   # time a block
RubyAPM.set_transaction_name("Webhooks/stripe")        # rename the current transaction
RubyAPM.add_attribute(:tenant, tenant.id)               # shown on traces
RubyAPM.notice_error(e)                                 # record a handled exception
RubyAPM.ignore_transaction!                             # drop this one (health checks…)
RubyAPM.in_transaction("Rake/import") { ... }           # instrument work outside requests/jobs

class PricingService
  include RubyAPM::MethodTracer
  trace_method :quote                 # Custom/PricingService#quote
  trace_class_method :for_region      # Custom/PricingService.for_region
end
```

Sidekiq workers are instrumented automatically when Sidekiq is loaded
(ActiveJob jobs on Sidekiq report under the job class name).

GraphQL schemas are instrumented automatically. To configure the tracer
yourself:

```ruby
class AppSchema < GraphQL::Schema
  trace_with RubyAPM::Instrumentation::GraphQL::Trace, trace_scalars: false
end
```

## Configuration

| Setting | Default | |
|---|---|---|
| `flush_interval` | 10 | seconds between batches |
| `apdex_t` | 500 | ms |
| `trace_threshold` | 300 | ms; slower transactions are trace candidates |
| `max_traces_per_flush` | 20 | slowest successful trace per transaction name, plus slowest failed (error or 5xx) one per name and error class; when over the limit, failed requests get up to half the slots and successful ones the rest, and either uses what the other leaves free |
| `slow_query_threshold` | 100 | ms; sampled with backtrace and EXPLAIN |
| `explain_slow_queries` | true | runs EXPLAIN on the reporter thread |
| `sql_backtrace_threshold` | 10 | ms; records the calling app frame |
| `n_plus_one_threshold` | 10 | identical statements per request |
| `graphql_field_trace_threshold` | 1 | ms; faster fields are counted but not kept in traces |
| `max_error_events_per_flush` | 100 | error events shipped per flush, at most 10 per error group; all occurrences are counted |
| `ignored_errors` | RecordNotFound, RoutingError, malformed request bodies, … | not counted as errors |
| `ignore_paths` | `/assets`, `/up`, `/favicon` | |
| `auto_instrument_paths` | `[]` | e.g. `%w[app/services]` |
| `instrument_instantiation` | false | split model instantiation out of ActiveRecord time |
| `capture_sentry_exceptions` | `true` | record every exception the app reports to Sentry |
| `error_message_filter` | `nil` | `->(message, error) { … }` to redact exception messages before they ship |
| `before_send` | `nil` | `->(event, exception) { … }` to change or drop error events, see below |
| `revision` | `RUBY_APM_REVISION`, `REVISION` file or `git rev-parse` | deploy markers |

Every `RUBY_APM_*` variable also accepts its pre-rename `NEW_FENIC_*` name, and
`NewFenic` remains an alias of `RubyAPM`, so apps set up for 0.1 keep reporting.

Run the tests with `bundle exec rake test` and the overhead benchmark with
`bundle exec ruby bench/overhead.rb`.

## What leaves the process

- SQL is shipped obfuscated: string and numeric literals become `?`, comments
  are dropped. A statement that cannot be parsed with certainty (a quote
  survives, or it reads differently under MySQL and standard quoting) is
  replaced by a redaction marker rather than risk a leak.
- EXPLAIN plans keep the planner's estimates and node structure; every literal
  is replaced. SQLite uses `EXPLAIN QUERY PLAN`; PostgreSQL EXPLAINs run with
  a 2 s statement timeout and 200 ms lock timeout.
- Database exception messages are scrubbed like SQL (PostgreSQL `DETAIL` lines
  are dropped); other messages pass through `error_message_filter` if set.
- Request paths and outbound HTTP paths have token-like segments replaced by
  `:redacted`; query strings, headers, bodies, GraphQL variables and job
  arguments are never captured.

## Changing or dropping events

```ruby
config.before_send = lambda do |event, exception|
  next nil if exception.is_a?(Timeout::Error) # send no event
  event["message"] = event["message"].gsub(/sk_\w+/, "[key]")
  event
end
```

`event` is a Hash with the [protocol's](docs/PROTOCOL.md) string keys, and what
you return is what ships. It runs once for each error occurrence, including
those past `max_error_events_per_flush` whose event is not sent, on the thread
that records it, so keep it fast. `exception` is nil for a 5xx response that no
exception explains. If the hook raises, the event ships unchanged and a warning
is logged; returning anything but a Hash or nil drops the event, with a warning.

A dropped event is still counted in its error group, which means the group's
class, message, backtrace and request path are still sent. To remove sensitive
text, change it and return the event, or use `error_message_filter`, which
covers dropped events too. Traces and slow queries do not pass through the hook.

## Errors and Sentry

The agent records exceptions that escape a request or job, the cause of any
5xx response (Rails' `action_dispatch.exception`, else an exception reported
through `Rails.error`), and, when sentry-ruby is loaded, every exception the app
reports to Sentry. It hooks `Sentry::Hub#capture_exception`, the path all of
Sentry's integrations and `Sentry.capture_exception` calls take, and applies
Sentry's `excluded_exceptions`, so error groups match Sentry's issues.

An exception the app catches and reports (`rescue => e; Sentry.capture_exception(e)`)
becomes a *handled* error group: listed with its backtrace, but the request or
job is not counted as failed. Reports outside any request or job are grouped
under `Background/unattributed`. Each exception object is recorded once, however
many times it is reported.
