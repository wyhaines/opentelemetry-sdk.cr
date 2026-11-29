# Upgrading the SDK from 0.x to 1.0

SDK 1.0.0 requires API `~> 1.0`. Update the SDK and any explicit API dependency together. See the [API migration guide](https://github.com/wyhaines/opentelemetry-api.cr/blob/main/UPGRADING.md) for spans, context and propagation, and the [instrumentation migration guide](https://github.com/wyhaines/opentelemetry-instrumentation.cr/blob/main/UPGRADING.md) for instrument setup and attribute changes.

## Install the provider explicitly

Requiring `opentelemetry-sdk` loads the implementation. Call `OpenTelemetry.configure` to install the provider and propagator that record and export traces. The call returns the installed `OpenTelemetry::SDK::Trace::TracerProvider`. The configuration block and its `service_name=`, `service_version=` and `exporter=` shorthands remain.

0.x

```crystal
# readme: skip
require "opentelemetry-sdk"

provider = OpenTelemetry.tracer_provider("catalog", "2.0")
tracer = provider.tracer("catalog", "2.0")
at_exit { OpenTelemetry.provider.shutdown }
```

1.0

```crystal
require "opentelemetry-sdk"

provider = OpenTelemetry.configure do |config|
  config.service_name = "catalog"
  config.service_version = "2.0"
end
tracer = provider.tracer("example.catalog", "2.0")
tracer.in_span("catalog.refresh") { }
result = OpenTelemetry::SDK.shutdown(5.seconds)
puts result
```

The first two arguments to `tracer` now describe its instrumentation scope. Service and deployment identity live on the resource. An application's installed SDK provider shuts down at exit by default with a five-second budget. Set `config.shutdown_on_exit = false` to opt out. Explicit `force_flush` and `shutdown` return `SDK::Result` (check `success?`, `failure?`, or `timeout?`).

Replace the old `OpenTelemetry.trace_provider`, its block and argument overloads, `tracer_provider(...)`, `provider`, and `config` with the provider returned by `configure` and code-level settings in that block. `OpenTelemetry.tracer_provider` now reads the global API provider. `OpenTelemetry::SDK.tracer_provider` reads the installed SDK provider, if present. Replace direct `OpenTelemetry::TracerProvider` construction and provider-level configuration setters with the keyword constructor and `add_span_processor`. Create tracers through their provider.

```crystal
require "opentelemetry-sdk"

resource = OpenTelemetry::SDK::Resources::Resource.create({"service.name" => "catalog"})
exporter = OpenTelemetry::Exporter::InMemory.new
processor = OpenTelemetry::SDK::Trace::SimpleSpanProcessor.new(exporter)
provider = OpenTelemetry::SDK::Trace::TracerProvider.new(resource: resource, span_processors: [processor])

provider.tracer("example.catalog").in_span("catalog.refresh") { }
provider.shutdown
```

Replace mutable `OpenTelemetry::Resource` attributes with `SDK::Resources::Resource.create` and `#merge`. Set a resource's schema URL using `Resource.create(..., schema_url: ...)` or a scope's schema URL using `provider.tracer(..., schema_url: ...)`.

## Export and configuration

The default exporter changes from Null to OTLP/HTTP protobuf with a Batch processor. The default sampler is ParentBased with an AlwaysOn root. Code settings now win over environment variables, which win over defaults. The Console exporter writes one OTLP JSON object per line in place of the old custom Stdout format. Update log consumers that parse those lines.

0.x

```crystal
# readme: skip
OpenTelemetry.configure do |config|
  config.exporter = OpenTelemetry::Exporter.new(variant: :stdout)
end
```

1.0, with a Simple processor for Console

```crystal
require "opentelemetry-sdk"

OpenTelemetry.configure do |config|
  exporter = OpenTelemetry::Exporter.new(variant: :console)
  config.add_span_processor(OpenTelemetry::SDK::Trace::SimpleSpanProcessor.new(exporter))
end
```

`config.exporter =` wraps the exporter in a Batch processor. Use `add_span_processor` to select another processor or add more than one. An enabled provider owns its exporters and processors. Create new instances for each configuration.

`OpenTelemetry::Exporter.new` now takes keyword options. Replace blocks that configure `Exporter::Http` with the keyword form. A literal `variant: :http` still selects OTLP/HTTP. An unknown literal fails compilation. An unknown runtime name reports a warning and selects Null, and runtime names use default options.

0.x

```crystal
# readme: skip
OpenTelemetry::Exporter.new(variant: :http) do |exporter|
  exporter.as(OpenTelemetry::Exporter::Http).endpoint = "http://collector:4318/v1/traces"
end
```

1.0

```crystal
require "opentelemetry-sdk"

OpenTelemetry.configure do |config|
  config.exporter = OpenTelemetry::Exporter.new(
    variant: :otlp,
    endpoint: "http://collector:4318/v1/traces",
  )
end
```

Replace `Exporter::Http` with `Exporter::OTLP`, `Exporter::Stdout` and `Exporter::IO` with `Exporter::Console`, and use `Exporter::InMemory` for inspecting exported snapshots in tests. For file output, pass `io:` to Console and close the caller-owned IO after the provider shuts down. Switch gRPC endpoints to OTLP/HTTP for 1.0.

| 0.x setting | 1.0 setting |
| --- | --- |
| `OTEL_SERVICE_VERSION` | `OTEL_RESOURCE_ATTRIBUTES=service.version=…` or `config.service_version = …` |
| `OTEL_SCHEMA_URL` | `schema_url:` on a resource or tracer, depending on what the URL describes |
| `OTEL_TRACES_EXPORTER=stdout` or `io` | `OTEL_TRACES_EXPORTER=console`. Use code for a caller-owned IO. |
| `OTEL_TRACES_EXPORTER=null` | `OTEL_TRACES_EXPORTER=none` |
| `OTEL_CRYSTAL_ENABLE_INSTRUMENTATION_SELF` | Remove it. SDK export runs with instrumentation suppressed. |

## Extension points

Replace `Exporter#handle` with `SDK::Trace::SpanExporter#export`. Exporters receive an array of immutable `SDK::Trace::SpanData` snapshots and an absolute `SDK::Deadline`. Return `SDK::Trace::ExportResult` from export and `SDK::Result` from lifecycle methods. Replace `Exporter::Elements`, `Exporter::{Abstract, Base, BufferedBase}` and `UnbufferedExporter`/`BufferedExporter` mixins with the new exporter interface and a Simple or Batch processor.

0.x extension method

```crystal
# readme: skip
def handle(elements : OpenTelemetry::Exporter::Elements)
  # Deliver elements.
end
```

1.0 example

```crystal
require "opentelemetry-sdk"

class DiscardingExporter < OpenTelemetry::SDK::Trace::SpanExporter
  def export(spans : Array(OpenTelemetry::SDK::Trace::SpanData),
             deadline : OpenTelemetry::SDK::Deadline) : OpenTelemetry::SDK::Trace::ExportResult
    deadline.expired? ? OpenTelemetry::SDK::Trace::ExportResult::Failure : OpenTelemetry::SDK::Trace::ExportResult::Success
  end

  def shutdown(timeout : Time::Span? = 30.seconds) : OpenTelemetry::SDK::Result
    OpenTelemetry::SDK::Result::Success
  end
end

OpenTelemetry.configure do |config|
  config.add_span_processor(OpenTelemetry::SDK::Trace::SimpleSpanProcessor.new(DiscardingExporter.new))
end
OpenTelemetry.tracer("example.exporter").in_span("check exporter") { }
OpenTelemetry::SDK.shutdown
```

The example is stateless and discards its input. Exporters with managed state should expose `shutdown?` and return Failure on export after shutdown. For integrations that need span start or end hooks, implement `SDK::Trace::SpanProcessor`. `on_start` receives a `ReadWriteSpan` and its parent context. `on_end` receives a `SpanData` snapshot.

Replace `Sampler#should_sample_impl` with `SDK::Trace::Sampler#should_sample`. It receives the parent `Context`, the new trace ID, span name, kind, attributes and links. Return a `SamplingResult` with a decision and the trace state to apply. Built-in samplers now live under `SDK::Trace`, for example `SDK::Trace::AlwaysOnSampler` and `SDK::Trace::ParentBasedSampler`.

0.x extension method

```crystal
# readme: skip
private def should_sample_impl(context, name, trace_id, kind, attributes, links) : OpenTelemetry::SamplingResult
  OpenTelemetry::SamplingResult.new(OpenTelemetry::SamplingResult::Decision::RecordAndSample)
end
```

1.0 example

```crystal
require "opentelemetry-sdk"

class SampleAll < OpenTelemetry::SDK::Trace::Sampler
  def description : String
    "SampleAll"
  end

  def should_sample(parent_context : OpenTelemetry::Context, trace_id : OpenTelemetry::Trace::TraceId,
                    name : String, kind : OpenTelemetry::Trace::SpanKind, attributes : OpenTelemetry::Attributes,
                    links : Indexable(OpenTelemetry::Trace::Link)) : OpenTelemetry::SDK::Trace::SamplingResult
    state = OpenTelemetry::Trace.span(parent_context).span_context.trace_state
    OpenTelemetry::SDK::Trace::SamplingResult.new(:record_and_sample, state)
  end
end

OpenTelemetry.configure do |config|
  config.sampler = SampleAll.new
end
OpenTelemetry.tracer("example.sampler").in_span("check sampler") { }
```

Replace `IdGenerator.new("unique")` with `SDK::Trace::IdGenerator::Chronological.new` if you need time-ordered trace IDs. The default generator is `SDK::Trace::RandomIdGenerator`, which replaces `IdGenerator::Random` and `IdGenerator.new("random")`. Custom generators implement `SDK::Trace::IdGenerator#trace_id` and `#span_id`, which return typed IDs.

0.x

```crystal
# readme: skip
OpenTelemetry.configure do |config|
  config.id_generator = OpenTelemetry::IdGenerator.new("unique")
end
```

1.0

```crystal
require "opentelemetry-sdk"

OpenTelemetry.configure do |config|
  config.id_generator = OpenTelemetry::SDK::Trace::IdGenerator::Chronological.new
end
```

## Removed signals and helpers

Remove references to OpenTelemetry `LogProvider`, `Log` and `LogRecord`, `MeterProvider`, `Meter`, `Counter`, the metrics `Instrument`, and `OpenTelemetry::Instrumentation.register` from the old SDK. Logs and metrics are unimplemented in 1.0. The instrumentation shard's Crystal Log integration still adds events to trace spans. The old logs, metrics, metrics configuration and trace configuration protobuf types were removed. Generated OTLP protobuf types and SDK codecs are internal.

Remove use of `Exception#span_status_message_set`, and use `span.record_exception` and `span.error!` where appropriate. Replace SDK-provided `String#lpad` and `#rpad` with standard Crystal methods. The SDK no longer overrides `HTTP.check_content_type_charset` or exposes the old `Fiber` properties. Use the API's `Context` helpers for activation. For a custom timestamp source, implement `OpenTelemetry::SDK::Clock` and install it with `OpenTelemetry::SDK.clock=`. You can pass `start_time:` and `end_time` to individual span operations. The API drops `csuuid` and `splay_tree_map`. The SDK drops `db`, `splay_tree_map`, `retriable` and `debug`, and uses `nbchannel` for batching and `csuuid` for the opt-in chronological generator.

Review the [runtime and exporter behavior](README.md#runtime-and-exporter-behavior) before choosing a shutdown deadline or deploying the Console exporter.
