module OpenTelemetry::Exporter
  # Namespace for the OTLP codecs. The HTTP exporter supplies the concrete implementation.
  # Concurrency: the codecs keep no shared mutable state.
  abstract class OTLP < SDK::Trace::SpanExporter
    # :nodoc:
    # Internal codec outside the SDK 1.0 API.
    private module Encoding
      def self.encode_with_isolation(spans : Array(SDK::Trace::SpanData), format : String, &)
        yield spans
      rescue ex
        # Retry through the complete encoder to catch failures during serialization.
        first_span_error = nil
        remaining = spans.select do |span|
          yield [span]
          true
        rescue error
          first_span_error ||= error
          false
        end
        raise ex unless first_span_error

        dropped = spans.size - remaining.size
        noun = dropped == 1 ? "span" : "spans"
        OpenTelemetry.handle_error(first_span_error, "Dropped #{dropped} #{noun} while encoding OTLP #{format}")
        yield remaining unless remaining.empty?
      end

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

      def self.scrub(value : String) : String
        value.valid_encoding? ? value : value.scrub
      end

      def self.nonempty_string(value : String?) : String?
        scrub(value) unless value.nil? || value.empty?
      end

      def self.each_attribute(entries : Attributes | Hash(String, AnyValue), &)
        if entries.any? { |key, _| !key.valid_encoding? }
          seen = Set(String).new
          entries.each do |key, value|
            repaired = scrub(key)
            yield repaired, value if seen.add?(repaired)
          end
        else
          entries.each { |key, value| yield key, value }
        end
      end

      def self.unwrap_attribute(value : AnyValue)
        raw = value.unwrap
        # The OTLP AnyValue mapping preserves invalid UTF-8 as the original bytes.
        raw.is_a?(String) && !raw.valid_encoding? ? raw.to_slice : raw
      end
    end
  end
end
