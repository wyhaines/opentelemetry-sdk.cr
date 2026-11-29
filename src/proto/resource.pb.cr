# Generated from opentelemetry-proto v1.11.1 by protobuf.cr 2.3.1. DO NOT EDIT.
# # Generated from opentelemetry/proto/resource/v1/resource.proto for opentelemetry.proto.resource.v1
require "protobuf"

require "./common.pb.cr"

# Namespace for OpenTelemetry protobuf definitions.
# Concurrency: namespace only.
module OpenTelemetry
  # :nodoc:
  # Internal protobuf definitions outside the SDK 1.0 API.
  # Concurrency: namespace only.
  module Proto
    # Namespace for Resource protobuf definitions.
    # Concurrency: namespace only.
    module Resource
      # Namespace for V1 protobuf definitions.
      # Concurrency: namespace only.
      module V1
        # The OTLP Resource protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct Resource
          include ::Protobuf::Message

          contract_of "proto3" do
            repeated :attributes, OpenTelemetry::Proto::Common::V1::KeyValue, 1
            optional :dropped_attributes_count, :uint32, 2
            repeated :entity_refs, OpenTelemetry::Proto::Common::V1::EntityRef, 3
          end
        end
      end
    end
  end
end
