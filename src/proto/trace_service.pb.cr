# Generated from opentelemetry-proto v1.11.1 by protobuf.cr 2.3.1. DO NOT EDIT.
# # Generated from opentelemetry/proto/collector/trace/v1/trace_service.proto for opentelemetry.proto.collector.trace.v1
require "protobuf"

require "./trace.pb.cr"

# Namespace for OpenTelemetry protobuf definitions.
# Concurrency: namespace only.
module OpenTelemetry
  # :nodoc:
  # Internal protobuf definitions outside the SDK 1.0 API.
  # Concurrency: namespace only.
  module Proto
    # Namespace for Collector protobuf definitions.
    # Concurrency: namespace only.
    module Collector
      # Namespace for Trace protobuf definitions.
      # Concurrency: namespace only.
      module Trace
        # Namespace for V1 protobuf definitions.
        # Concurrency: namespace only.
        module V1
          # The OTLP ExportTraceServiceRequest protobuf message.
          # Concurrency: mutable. Synchronize shared access.
          struct ExportTraceServiceRequest
            include ::Protobuf::Message

            contract_of "proto3" do
              repeated :resource_spans, OpenTelemetry::Proto::Trace::V1::ResourceSpans, 1
            end
          end

          # The OTLP ExportTraceServiceResponse protobuf message.
          # Concurrency: mutable. Synchronize shared access.
          struct ExportTraceServiceResponse
            include ::Protobuf::Message

            contract_of "proto3" do
              optional :partial_success, ExportTracePartialSuccess, 1
            end
          end

          # The OTLP ExportTracePartialSuccess protobuf message.
          # Concurrency: mutable. Synchronize shared access.
          struct ExportTracePartialSuccess
            include ::Protobuf::Message

            contract_of "proto3" do
              optional :rejected_spans, :int64, 1
              optional :error_message, :string, 2
            end
          end
        end
      end
    end
  end
end
