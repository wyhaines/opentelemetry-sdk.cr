![OpenTelemetry CI](https://img.shields.io/github/actions/workflow/status/wyhaines/opentelemetry-sdk.cr/ci.yml?branch=main&style=for-the-badge&logo=GitHub)
[![GitHub release](https://img.shields.io/github/release/wyhaines/opentelemetry-sdk.cr.svg?style=for-the-badge)](https://github.com/wyhaines/opentelemetry-sdk.cr/releases)
![GitHub commits since latest release (by SemVer)](https://img.shields.io/github/commits-since/wyhaines/opentelemetry-sdk.cr/latest?style=for-the-badge)

# OpenTelemetry-SDK

The OpenTelemetry SDK for Crystal records, processes, and exports traces through the OpenTelemetry API shard.

The SDK implements the trace SDK from OpenTelemetry Specification v1.63.0 and exports over OTLP/HTTP using OTLP proto v1.11.1. The instrumentation shard supplies attributes based on Semantic Conventions v1.45.0. The SDK exports those attributes as supplied, subject to configured limits. The API and SDK are versioned independently. SDK 1.0.0 requires API `~> 1.0`.

Traces are stable. Logs and metrics are unimplemented in 1.0. See [Upgrading from 0.x](UPGRADING.md).

## Installation

Add the SDK to your `shard.yml` and run `shards install`. Applications that also declare the API directly can use `~> 1.0` for both dependencies.

```yaml
dependencies:
  opentelemetry-sdk:
    github: wyhaines/opentelemetry-sdk.cr
    version: ~> 1.0
```

## Usage

Call `OpenTelemetry.configure` early in application startup to install the global provider and propagators. The service name and version describe the resource. The tracer name and version describe the instrumentation scope.

```crystal
require "opentelemetry-sdk"

OpenTelemetry.configure do |config|
  config.service_name = "catalog"
  config.service_version = "2.0"
end

tracer = OpenTelemetry.tracer("example.catalog.http")
tracer.in_span("list products", kind: :server, attributes: {"http.request.method" => "GET"}) do |span|
  span.add_event("reading catalog")
  tracer.in_span("read products") do |child|
    child["cache.hit"] = true
  end
end
```

The defaults are a ParentBased sampler with an AlwaysOn root, W3C Trace Context and Baggage propagation, and a Batch processor exporting OTLP/HTTP protobuf to `http://localhost:4318/v1/traces`. Call `OpenTelemetry.configure` without a block to use environment settings and defaults. Code settings take precedence over environment variables, followed by defaults.

```crystal
require "opentelemetry-sdk"

provider = OpenTelemetry.configure do |config|
  config.service_name = "catalog"
  config.exporter = OpenTelemetry::Exporter.new(
    variant: :otlp,
    endpoint: "https://collector.example.com/v1/traces",
    protocol: OpenTelemetry::Exporter::OTLP::Protocol::HttpJson,
    compression: OpenTelemetry::Exporter::OTLP::Compression::Gzip,
  )
end

tracer = provider.tracer("example.catalog.jobs")
tracer.in_span("refresh catalog") { }
```

An enabled provider takes ownership of its processors and exporters. Give each `configure` call fresh instances. `config.exporter =` adds a Batch processor around the exporter. Use `config.add_span_processor` to choose a processor explicitly. To run an independent provider, construct `OpenTelemetry::SDK::Trace::TracerProvider` with a resource and processors, and obtain tracers from it directly. That provider needs an explicit shutdown.

## Environment variables

| Settings | Variables and values |
| --- | --- |
| SDK and resource | `OTEL_SDK_DISABLED`, `OTEL_SERVICE_NAME`, `OTEL_RESOURCE_ATTRIBUTES`. Use `service.version` in resource attributes. |
| Diagnostics | `OTEL_LOG_LEVEL` accepts `none`, `error`, `warn`, `info`, and `debug`. The default is `info`. |
| Propagators | `OTEL_PROPAGATORS` accepts a comma-separated list of `tracecontext`, `baggage`, `b3`, `b3multi`, or `none`. |
| Samplers | `OTEL_TRACES_SAMPLER` accepts `always_on`, `always_off`, `traceidratio`, `parentbased_always_on`, `parentbased_always_off`, and `parentbased_traceidratio`. For ratio samplers, set `OTEL_TRACES_SAMPLER_ARG` to a number from 0 through 1. |
| Exporters | `OTEL_TRACES_EXPORTER` accepts `otlp` (Batch processor), `console` (Simple processor), and `none` (no processors). Explicitly configured processors or exporters take precedence. |
| Batch processor | `OTEL_BSP_SCHEDULE_DELAY`, `OTEL_BSP_EXPORT_TIMEOUT`, `OTEL_BSP_MAX_QUEUE_SIZE`, `OTEL_BSP_MAX_EXPORT_BATCH_SIZE`. Durations use milliseconds. |
| Limits | `OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT`, `OTEL_ATTRIBUTE_COUNT_LIMIT`, `OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT`, `OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT`, `OTEL_SPAN_EVENT_COUNT_LIMIT`, `OTEL_SPAN_LINK_COUNT_LIMIT`, `OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT`, `OTEL_LINK_ATTRIBUTE_COUNT_LIMIT`. |
| OTLP/HTTP | `OTEL_EXPORTER_OTLP_[TRACES_]ENDPOINT`, `_HEADERS`, `_PROTOCOL` (`http/protobuf` or `http/json`), `_COMPRESSION` (`none` or `gzip`), `_TIMEOUT` (milliseconds, 0 for unlimited), `_CERTIFICATE`, `_CLIENT_CERTIFICATE`, `_CLIENT_KEY`. |

A valid OTLP trace-specific setting takes precedence over its generic counterpart. The generic endpoint is a base URL to which the exporter appends `v1/traces`. A trace-specific endpoint or a code-level `endpoint:` is a full URL. Header values can be percent-encoded in the comma-separated `key=value` list. The OTLP codecs and generated protobuf types under `OpenTelemetry::Proto` are SDK internals.

## Flush and shutdown

`OpenTelemetry::SDK.force_flush` and `OpenTelemetry::SDK.shutdown` act on the installed SDK provider and return `SDK::Result` (`Success`, `Failure`, or `Timeout`). They take an optional timeout, which defaults to 30 seconds. The installed provider shuts down at process exit with a five-second budget by default. Set `config.shutdown_on_exit = false` to manage its lifecycle yourself.

```crystal
require "opentelemetry-sdk"

OpenTelemetry.configure
OpenTelemetry.tracer("example.worker").in_span("finish work") { }
result = OpenTelemetry::SDK.shutdown(5.seconds)
puts result
```

## Runtime and exporter behavior

- **Console and diagnostics.** Console writes OTLP JSON lines synchronously. Its writes to STDOUT or a caller-provided IO can block past export and lifecycle deadlines. When writing to process STDOUT, it inherits Crystal's broken-pipe behavior. For production Console output, pass a caller-owned IO such as a `File` and close it after provider shutdown. The SDK's default diagnostics go to STDERR.
- **OTLP DNS and deadlines.** One deadline covers encoding, all HTTP attempts, and retry waits. It uses the earlier of the OTLP timeout and the processor's deadline. On Crystal 1.19 and 1.20 with the default runtime, a blocking hostname lookup can hold the scheduler past the export deadline. The export returns failure once the lookup finishes and skips a connection when the deadline has passed. This also applies to newer Crystal builds with execution contexts disabled. Keep-alive reuse avoids a new lookup. For strict deadlines, use an IP-literal endpoint, compile with `-Dpreview_mt -Dexecution_context` on 1.19 or 1.20, or use Crystal 1.21 or later with its default runtime. With execution contexts, 1.19 offloads DNS to a one-shot `Isolated` context and 1.20 and later use `Fiber.syscall`.
- **Context inheritance.** New fibers inherit their creator's current OpenTelemetry context. On Crystal 1.19 and 1.20 with `-Dpreview_mt -Dexecution_context`, `Fiber::ExecutionContext::Isolated` creates its fiber on the new thread, where it starts at root. Capture `OpenTelemetry::Context.current` before handing off work and run it through `ctx.wrap { ... }`. This also works for existing worker fibers. Start long-lived background fibers under `Context.root` when they should start their own traces.
- **Shutdown inside callbacks.** If you call provider `shutdown` from a sampler or processor callback on that provider, it waits for the active callback, including the call that invoked it, until its deadline. Call shutdown after the callback returns or from a separate lifecycle task. Supply a finite timeout if calling it from the callback.
- **Simple processor reentrancy.** A `force_flush` called on the same fiber from inside that Simple processor's exporter excludes the in-flight export. If other admitted span ends are queued behind it, the call returns `Timeout` immediately. Otherwise it calls the exporter's `force_flush` with the remaining budget.

See the [generated SDK reference](https://wyhaines.github.io/opentelemetry-sdk.cr/). The Crystal OpenTelemetry community is on [Discord](https://discord.gg/WKe9WWJ3HE).

## Contributing

1. Fork it (https://github.com/wyhaines/opentelemetry-sdk.cr/fork)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Kirk Haines](https://github.com/wyhaines) - creator and maintainer

![GitHub code size in bytes](https://img.shields.io/github/languages/code-size/wyhaines/opentelemetry-sdk.cr?style=for-the-badge)
![GitHub issues](https://img.shields.io/github/issues/wyhaines/opentelemetry-sdk.cr?style=for-the-badge)

[Contributing]: #contributing
