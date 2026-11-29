require "protobuf"

# :nodoc:
# Internal protobuf definitions outside the SDK 1.0 API.
module OpenTelemetry::Proto
  # The Google API protobuf namespace.
  # Concurrency: namespace only.
  module Google
    # Protobuf messages used by Google RPC services.
    # Concurrency: namespace only.
    module Rpc
      # A google.rpc.Status error with opaque, serialized Any details.
      # Concurrency: mutable. Synchronize shared access.
      struct Status
        include ::Protobuf::Message

        contract_of "proto3" do
          optional :code, :int32, 1
          optional :message, :string, 2
          repeated :details, :bytes, 3
        end
      end
    end
  end
end
