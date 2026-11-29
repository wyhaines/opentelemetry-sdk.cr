# Generated from opentelemetry-proto v1.11.1 by protobuf.cr 2.3.1. DO NOT EDIT.
# # Generated from opentelemetry/proto/trace/v1/trace.proto for opentelemetry.proto.trace.v1
require "protobuf"

require "./common.pb.cr"
require "./resource.pb.cr"

# Namespace for OpenTelemetry protobuf definitions.
# Concurrency: namespace only.
module OpenTelemetry
  # :nodoc:
  # Internal protobuf definitions outside the SDK 1.0 API.
  # Concurrency: namespace only.
  module Proto
    # Namespace for Trace protobuf definitions.
    # Concurrency: namespace only.
    module Trace
      # Namespace for V1 protobuf definitions.
      # Concurrency: namespace only.
      module V1
        # The OTLP SpanFlags protobuf enum.
        # Concurrency: immutable.
        enum SpanFlags
          DO_NOT_USE                      =   0
          SPANFLAGSDONOTUSE               =   0 # ameba:disable Lint/DuplicateEnumValue
          TRACE_FLAGS_MASK                = 255
          SPANFLAGSTRACEFLAGSMASK         = 255 # ameba:disable Lint/DuplicateEnumValue
          CONTEXT_HAS_IS_REMOTE_MASK      = 256
          SPANFLAGSCONTEXTHASISREMOTEMASK = 256 # ameba:disable Lint/DuplicateEnumValue
          CONTEXT_IS_REMOTE_MASK          = 512
          SPANFLAGSCONTEXTISREMOTEMASK    = 512 # ameba:disable Lint/DuplicateEnumValue
        end

        # The OTLP TracesData protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct TracesData
          include ::Protobuf::Message

          contract_of "proto3" do
            repeated :resource_spans, ResourceSpans, 1
          end
        end

        # The OTLP ResourceSpans protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct ResourceSpans
          include ::Protobuf::Message

          contract_of "proto3" do
            optional :resource, OpenTelemetry::Proto::Resource::V1::Resource, 1
            repeated :scope_spans, ScopeSpans, 2
            optional :schema_url, :string, 3
          end
        end

        # The OTLP ScopeSpans protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct ScopeSpans
          include ::Protobuf::Message

          contract_of "proto3" do
            optional :scope, OpenTelemetry::Proto::Common::V1::InstrumentationScope, 1
            repeated :spans, Span, 2
            optional :schema_url, :string, 3
          end
        end

        # The OTLP Span protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct Span
          include ::Protobuf::Message
          # The OTLP SpanKind protobuf enum.
          # Concurrency: immutable.
          enum SpanKind
            UNSPECIFIED         = 0
            SPANKINDUNSPECIFIED = 0 # ameba:disable Lint/DuplicateEnumValue
            INTERNAL            = 1
            SPANKINDINTERNAL    = 1 # ameba:disable Lint/DuplicateEnumValue
            SERVER              = 2
            SPANKINDSERVER      = 2 # ameba:disable Lint/DuplicateEnumValue
            CLIENT              = 3
            SPANKINDCLIENT      = 3 # ameba:disable Lint/DuplicateEnumValue
            PRODUCER            = 4
            SPANKINDPRODUCER    = 4 # ameba:disable Lint/DuplicateEnumValue
            CONSUMER            = 5
            SPANKINDCONSUMER    = 5 # ameba:disable Lint/DuplicateEnumValue
          end

          # The OTLP Event protobuf message.
          # Concurrency: mutable. Synchronize shared access.
          struct Event
            include ::Protobuf::Message

            contract_of "proto3" do
              optional :time_unix_nano, :fixed64, 1
              optional :name, :string, 2
              repeated :attributes, OpenTelemetry::Proto::Common::V1::KeyValue, 3
              optional :dropped_attributes_count, :uint32, 4
            end
          end

          # The OTLP Link protobuf message.
          # Concurrency: mutable. Synchronize shared access.
          struct Link
            include ::Protobuf::Message

            contract_of "proto3" do
              optional :trace_id, :bytes, 1
              optional :span_id, :bytes, 2
              optional :trace_state, :string, 3
              repeated :attributes, OpenTelemetry::Proto::Common::V1::KeyValue, 4
              optional :dropped_attributes_count, :uint32, 5
              optional :flags, :fixed32, 6
            end
          end

          contract_of "proto3" do
            optional :trace_id, :bytes, 1
            optional :span_id, :bytes, 2
            optional :trace_state, :string, 3
            optional :parent_span_id, :bytes, 4
            optional :flags, :fixed32, 16
            optional :name, :string, 5
            optional :kind, Span::SpanKind, 6
            optional :start_time_unix_nano, :fixed64, 7
            optional :end_time_unix_nano, :fixed64, 8
            repeated :attributes, OpenTelemetry::Proto::Common::V1::KeyValue, 9
            optional :dropped_attributes_count, :uint32, 10
            repeated :events, Span::Event, 11
            optional :dropped_events_count, :uint32, 12
            repeated :links, Span::Link, 13
            optional :dropped_links_count, :uint32, 14
            optional :status, Status, 15
          end
        end

        # The OTLP Status protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct Status
          include ::Protobuf::Message
          # The OTLP StatusCode protobuf enum.
          # Concurrency: immutable.
          enum StatusCode
            UNSET           = 0
            STATUSCODEUNSET = 0 # ameba:disable Lint/DuplicateEnumValue
            OK              = 1
            STATUSCODEOK    = 1 # ameba:disable Lint/DuplicateEnumValue
            ERROR           = 2
            STATUSCODEERROR = 2 # ameba:disable Lint/DuplicateEnumValue
          end

          contract_of "proto3" do
            optional :message, :string, 2
            optional :code, Status::StatusCode, 3
          end
        end
      end
    end
  end
end
