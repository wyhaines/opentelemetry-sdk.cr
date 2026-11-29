module OpenTelemetry::Exporter
  # Namespace for the OTLP codecs. The HTTP exporter supplies the concrete implementation.
  # Concurrency: the codecs keep no shared mutable state.
  abstract class OTLP < SDK::Trace::SpanExporter
    private module Encoding
      def self.group_spans(spans : Array(SDK::Trace::SpanData))
        resources = {} of SDK::Resources::Resource => Hash(InstrumentationScope, Array(SDK::Trace::SpanData))
        spans.each do |span|
          scopes = resources.put_if_absent(span.resource) { {} of InstrumentationScope => Array(SDK::Trace::SpanData) }
          scopes.put_if_absent(span.instrumentation_scope) { [] of SDK::Trace::SpanData } << span
        end
        resources
      end

      def self.flags(trace_flags : ::OpenTelemetry::Trace::TraceFlags, remote : Bool) : UInt32
        trace_flags.value.to_u32 | 0x100_u32 | (remote ? 0x200_u32 : 0_u32)
      end

      def self.timestamp(time : Time) : UInt64
        time.to_unix_ns.to_u64
      end

      def self.nonempty(value : String?) : String?
        value unless value.nil? || value.empty?
      end
    end
  end
end
