require "base64"
require "json"

class OpenTelemetry::Exporter::OTLP
  # Encodes finished spans as OTLP JSON for TracesData or ExportTraceServiceRequest.
  # Concurrency: stateless and safe for concurrent use with separate or read-only batches.
  # :nodoc:
  # Internal codec outside the SDK 1.0 API.
  module JsonEncoder
    # Returns one JSON object and reports any spans dropped during encoding.
    # Returns nil when encoding fails for the entire request.
    def self.encode(spans : Array(SDK::Trace::SpanData)) : String?
      Encoding.encode_with_isolation(spans, "JSON") { |batch| encode_batch(batch) }
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not encode OTLP JSON")
      nil
    end

    private def self.encode_batch(spans : Array(SDK::Trace::SpanData)) : String
      resources = Encoding.group_spans(spans)
      JSON.build do |json|
        json.object do
          unless resources.empty?
            json.field "resourceSpans" do
              json.array do
                resources.each { |resource, scopes| write_resource_spans(json, resource, scopes) }
              end
            end
          end
        end
      end
    end

    private def self.write_resource_spans(json, resource, scopes) : Nil
      json.object do
        json.field("resource") { json.object { write_entries(json, "attributes", resource.attributes) } }
        json.field("scopeSpans") do
          json.array do
            scopes.each { |scope, spans| write_scope_spans(json, scope, spans) }
          end
        end
        write_string(json, "schemaUrl", resource.schema_url)
      end
    end

    private def self.write_scope_spans(json, scope, spans) : Nil
      json.object do
        json.field "scope" do
          json.object do
            write_string(json, "name", scope.name)
            write_string(json, "version", scope.version)
            write_entries(json, "attributes", scope.attributes)
          end
        end
        json.field("spans") { json.array { spans.each { |span| write_span(json, span) } } }
        write_string(json, "schemaUrl", scope.schema_url)
      end
    end

    private def self.write_span(json, span : SDK::Trace::SpanData) : Nil
      context = span.span_context
      parent = span.parent_span_context
      json.object do
        write_context(json, context)
        json.field("parentSpanId", parent.span_id.hex) if parent.valid?
        json.field("flags", Encoding.flags(context.trace_flags, parent.remote?))
        write_string(json, "name", span.name)
        json.field("kind", span.kind.value + 1)
        write_timestamp(json, "startTimeUnixNano", span.start_time)
        if end_time = span.end_time
          write_timestamp(json, "endTimeUnixNano", end_time)
        end
        write_attributes(json, span.attributes, span.dropped_attributes_count)
        unless span.events.empty?
          json.field("events") { json.array { span.events.each { |event| write_event(json, event) } } }
        end
        json.field("droppedEventsCount", span.dropped_events_count) unless span.dropped_events_count.zero?
        unless span.links.empty?
          json.field("links") { json.array { span.links.each { |link| write_link(json, link) } } }
        end
        json.field("droppedLinksCount", span.dropped_links_count) unless span.dropped_links_count.zero?
        write_status(json, span.status)
      end
    end

    private def self.write_context(json, context) : Nil
      json.field("traceId", context.trace_id.hex)
      json.field("spanId", context.span_id.hex)
      write_string(json, "traceState", context.trace_state.to_header)
    end

    private def self.write_event(json, event) : Nil
      json.object do
        write_string(json, "name", event.name)
        write_timestamp(json, "timeUnixNano", event.timestamp)
        write_attributes(json, event.attributes, event.dropped_attributes_count)
      end
    end

    private def self.write_link(json, link) : Nil
      json.object do
        context = link.span_context
        write_context(json, context)
        write_attributes(json, link.attributes, link.dropped_attributes_count)
        json.field("flags", Encoding.flags(context.trace_flags, context.remote?))
      end
    end

    private def self.write_status(json, status) : Nil
      return if status.code.unset?

      json.field "status" do
        json.object do
          json.field("code", status.code.value)
          write_string(json, "message", status.description)
        end
      end
    end

    private def self.write_attributes(json, attributes, dropped : UInt32) : Nil
      write_entries(json, "attributes", attributes)
      json.field("droppedAttributesCount", dropped) unless dropped.zero?
    end

    private def self.write_entries(json, field, entries) : Nil
      return if entries.empty?

      json.field(field) do
        json.array do
          Encoding.each_attribute(entries) do |key, value|
            json.object do
              write_string(json, "key", key)
              json.field("value") { write_any_value(json, value) }
            end
          end
        end
      end
    end

    private def self.write_any_value(json, value : AnyValue) : Nil
      json.object do
        case raw = Encoding.unwrap_attribute(value)
        when Bool
          json.field("boolValue", raw)
        when Int64
          json.field("intValue", raw.to_s)
        when Float64
          json.field("doubleValue", double_value(raw))
        when String
          json.field("stringValue", raw)
        when Bytes
          json.field("bytesValue", Base64.strict_encode(raw))
        when Array(AnyValue)
          json.field("arrayValue") do
            json.object do
              unless raw.empty?
                json.field("values") { json.array { raw.each { |entry| write_any_value(json, entry) } } }
              end
            end
          end
        when Hash(String, AnyValue)
          json.field("kvlistValue") { json.object { write_entries(json, "values", raw) } }
        end
      end
    end

    private def self.double_value(value : Float64) : Float64 | String
      return "NaN" if value.nan?

      case value.infinite?
      when -1 then "-Infinity"
      when  1 then "Infinity"
      else         value
      end
    end

    private def self.write_string(json, field, value : String?) : Nil
      if string = Encoding.nonempty_string(value)
        json.field(field, string)
      end
    end

    private def self.write_timestamp(json, field, time : Time) : Nil
      value = Encoding.timestamp(time)
      json.field(field, value.to_s) unless value.zero?
    end
  end
end
