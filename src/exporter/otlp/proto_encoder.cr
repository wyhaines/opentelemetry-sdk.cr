require "../../proto/trace_service.pb"

class OpenTelemetry::Exporter::OTLP
  # Encodes finished spans as a binary OTLP ExportTraceServiceRequest.
  # Concurrency: stateless and safe for concurrent use with separate or read-only batches.
  # :nodoc:
  # Internal codec outside the SDK 1.0 API.
  module ProtoEncoder
    private alias Common = ::OpenTelemetry::Proto::Common::V1
    private alias Resource = ::OpenTelemetry::Proto::Resource::V1::Resource
    private alias Trace = ::OpenTelemetry::Proto::Trace::V1
    private alias Request = ::OpenTelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest

    # Returns the request bytes and reports any spans dropped during encoding.
    # Returns nil when encoding fails for the entire request.
    def self.encode(spans : Array(SDK::Trace::SpanData)) : Bytes?
      Encoding.encode_with_isolation(spans, "protobuf") { |batch| encode_batch(batch) }
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not encode OTLP protobuf")
      nil
    end

    private def self.encode_batch(spans : Array(SDK::Trace::SpanData)) : Bytes
      groups = Encoding.group_spans(spans).map do |resource, scopes|
        scope_spans = scopes.map do |scope, batch|
          Trace::ScopeSpans.new(
            scope: Common::InstrumentationScope.new(
              name: Encoding.scrub(scope.name), version: Encoding.nonempty_string(scope.version), attributes: attributes(scope.attributes)),
            spans: batch.map { |span| encode_span(span) },
            schema_url: Encoding.nonempty_string(scope.schema_url))
        end
        Trace::ResourceSpans.new(
          resource: Resource.new(attributes: attributes(resource.attributes)),
          scope_spans: scope_spans, schema_url: Encoding.nonempty_string(resource.schema_url))
      end
      Request.new(resource_spans: groups).to_protobuf.to_slice
    end

    private def self.encode_span(span : SDK::Trace::SpanData) : Trace::Span
      context = span.span_context
      parent = span.parent_span_context
      Trace::Span.new(
        trace_id: context.trace_id.bytes,
        span_id: context.span_id.bytes,
        trace_state: Encoding.nonempty_string(context.trace_state.to_header),
        parent_span_id: parent.valid? ? parent.span_id.bytes : nil,
        flags: Encoding.flags(context.trace_flags, parent.remote?),
        name: Encoding.scrub(span.name),
        kind: Trace::Span::SpanKind.new(span.kind.value + 1),
        start_time_unix_nano: Encoding.timestamp(span.start_time),
        end_time_unix_nano: span.end_time.try { |time| Encoding.timestamp(time) },
        attributes: attributes(span.attributes),
        dropped_attributes_count: span.dropped_attributes_count,
        events: span.events.map { |event| encode_event(event) },
        dropped_events_count: span.dropped_events_count,
        links: span.links.map { |link| encode_link(link) },
        dropped_links_count: span.dropped_links_count,
        status: encode_status(span.status))
    end

    private def self.encode_event(event : SDK::Trace::Event) : Trace::Span::Event
      Trace::Span::Event.new(
        time_unix_nano: Encoding.timestamp(event.timestamp),
        name: Encoding.scrub(event.name),
        attributes: attributes(event.attributes),
        dropped_attributes_count: event.dropped_attributes_count)
    end

    private def self.encode_link(link : SDK::Trace::LinkData) : Trace::Span::Link
      context = link.span_context
      Trace::Span::Link.new(
        trace_id: context.trace_id.bytes,
        span_id: context.span_id.bytes,
        trace_state: Encoding.nonempty_string(context.trace_state.to_header),
        attributes: attributes(link.attributes),
        dropped_attributes_count: link.dropped_attributes_count,
        flags: Encoding.flags(context.trace_flags, context.remote?))
    end

    private def self.encode_status(status : ::OpenTelemetry::Trace::Status) : Trace::Status?
      return if status.code.unset?

      Trace::Status.new(
        code: Trace::Status::StatusCode.new(status.code.value),
        message: Encoding.nonempty_string(status.description))
    end

    private def self.attributes(entries : Attributes | Hash(String, AnyValue)) : Array(Common::KeyValue)
      values = [] of Common::KeyValue
      Encoding.each_attribute(entries) do |key, value|
        values << Common::KeyValue.new(key: key, value: any_value(value))
      end
      values
    end

    private def self.any_value(value : AnyValue) : Common::AnyValue
      case raw = Encoding.unwrap_attribute(value)
      when Bool
        Common::AnyValue.new(bool_value: raw)
      when Int64
        Common::AnyValue.new(int_value: raw)
      when Float64
        Common::AnyValue.new(double_value: raw)
      when String
        Common::AnyValue.new(string_value: raw)
      when Bytes
        Common::AnyValue.new(bytes_value: raw)
      when Array(AnyValue)
        Common::AnyValue.new(array_value: Common::ArrayValue.new(values: raw.map { |entry| any_value(entry) }))
      when Hash(String, AnyValue)
        Common::AnyValue.new(kvlist_value: Common::KeyValueList.new(values: attributes(raw)))
      else
        Common::AnyValue.new
      end
    end
  end
end
