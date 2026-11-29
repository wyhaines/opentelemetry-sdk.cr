# Changelog

## 1.0.0 (unreleased)

SDK 1.0.0 requires API `~> 1.0` and implements the stable trace SDK from OpenTelemetry Specification v1.63.0. OTLP/HTTP uses OTLP proto v1.11.1. The instrumentation shard uses Semantic Conventions v1.45.0. Logs and metrics are unimplemented in 1.0.

- **Tracing.** Providers use immutable resources, named instrumentation scopes, span limits, typed IDs, and immutable span data for export. The default sampler is ParentBased with an AlwaysOn root. Random IDs are the default, with chronological IDs available by configuration.
- **Processing and lifecycle.** Simple, Batch, and Multi processors use the new lifecycle interfaces. Batch workers export over a bounded queue by default. Flush and shutdown report a typed result. The installed SDK shuts down at exit by default.
- **Export.** OTLP/HTTP supports protobuf and JSON, gzip, TLS, retries, deadlines, and connection reuse. Export suppresses instrumentation. Console emits OTLP JSON lines, and InMemory captures span snapshots for inspection. SDK diagnostics go to STDERR.
- **Configuration.** Applications install the provider with `OpenTelemetry.configure`. Explicit settings override environment variables, followed by defaults. OTLP replaces Null as the default exporter. Legacy exporter interfaces, OTLP/gRPC, the old Logs and Metrics types, and nonstandard environment settings were removed.

See [Upgrading from 0.x](UPGRADING.md).
