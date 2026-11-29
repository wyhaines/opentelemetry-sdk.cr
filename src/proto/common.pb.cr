# Generated from opentelemetry-proto v1.11.1 by protobuf.cr 2.3.1. DO NOT EDIT.
# # Generated from opentelemetry/proto/common/v1/common.proto for opentelemetry.proto.common.v1
require "protobuf"

# Namespace for OpenTelemetry protobuf definitions.
# Concurrency: namespace only.
module OpenTelemetry
  # :nodoc:
  # Internal protobuf definitions outside the SDK 1.0 API.
  # Concurrency: namespace only.
  module Proto
    # Namespace for Common protobuf definitions.
    # Concurrency: namespace only.
    module Common
      # Namespace for V1 protobuf definitions.
      # Concurrency: namespace only.
      module V1
        # The OTLP AnyValue protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct AnyValue
          include ::Protobuf::Message

          contract_of "proto3" do
            optional :string_value, :string, 1
            optional :bool_value, :bool, 2
            optional :int_value, :int64, 3
            optional :double_value, :double, 4
            optional :array_value, ArrayValue, 5
            optional :kvlist_value, KeyValueList, 6
            optional :bytes_value, :bytes, 7
            optional :string_value_strindex, :int32, 8
          end
        end

        # The OTLP ArrayValue protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct ArrayValue
          include ::Protobuf::Message

          contract_of "proto3" do
            repeated :values, AnyValue, 1
          end
        end

        # The OTLP KeyValueList protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct KeyValueList
          include ::Protobuf::Message

          contract_of "proto3" do
            repeated :values, KeyValue, 1
          end
        end

        # The OTLP KeyValue protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct KeyValue
          include ::Protobuf::Message

          contract_of "proto3" do
            optional :key, :string, 1
            optional :value, AnyValue, 2
            optional :key_strindex, :int32, 3
          end
        end

        # The OTLP InstrumentationScope protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct InstrumentationScope
          include ::Protobuf::Message

          contract_of "proto3" do
            optional :name, :string, 1
            optional :version, :string, 2
            repeated :attributes, KeyValue, 3
            optional :dropped_attributes_count, :uint32, 4
          end
        end

        # The OTLP EntityRef protobuf message.
        # Concurrency: mutable. Synchronize shared access.
        struct EntityRef
          include ::Protobuf::Message

          contract_of "proto3" do
            optional :schema_url, :string, 1
            optional :type, :string, 2
            repeated :id_keys, :string, 3
            repeated :description_keys, :string, 4
          end
        end
      end
    end
  end
end
