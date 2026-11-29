#!/bin/sh
set -eu

proto_dir=${1:-${PROTO_DIR:-}}
if [ "$#" -gt 1 ] || [ -z "$proto_dir" ]; then
  echo "Usage: $0 PROTO_DIR (opentelemetry-proto v1.11.1 checkout)" >&2
  exit 1
fi
proto_dir=$(cd "$proto_dir" && pwd)
cd "$(dirname "$0")/.."

# Build the plugin first with:
# crystal build lib/protobuf/bin/protoc-gen-crystal.cr -o bin/protoc-gen-crystal
if [ ! -x bin/protoc-gen-crystal ]; then
  echo "Build bin/protoc-gen-crystal from protobuf.cr 2.3.1 first." >&2
  exit 1
fi

staging=$(mktemp -d bin/proto-gen.XXXXXX)
trap 'rm -rf "$staging"' EXIT
protoc --plugin=protoc-gen-crystal=bin/protoc-gen-crystal \
  -I "$proto_dir" --crystal_out="$staging" \
  opentelemetry/proto/common/v1/common.proto \
  opentelemetry/proto/resource/v1/resource.proto \
  opentelemetry/proto/trace/v1/trace.proto \
  opentelemetry/proto/collector/trace/v1/trace_service.proto

for name in common resource trace trace_service; do
  # The generator omits proto source comments and capitalizes the root package differently.
  sed 's/\bOpentelemetry\b/OpenTelemetry/g' "$staging/$name.pb.cr" | awk '
    BEGIN { print "# Generated from opentelemetry-proto v1.11.1 by protobuf.cr 2.3.1. DO NOT EDIT." }
    /^[[:space:]]*(module|struct|enum) / {
      match($0, /^[[:space:]]*/)
      indent = substr($0, 1, RLENGTH)
      if ($1 == "module") {
        if ($2 == "Proto") {
          print indent "# :nodoc:"
          print indent "# Internal protobuf definitions outside the SDK 1.0 API."
        } else {
          print indent "# Namespace for " $2 " protobuf definitions."
        }
        print indent "# Concurrency: namespace only."
      } else if ($1 == "struct") {
        print indent "# The OTLP " $2 " protobuf message."
        print indent "# Concurrency: mutable. Synchronize shared access."
      } else {
        enum_number++
        print indent "# The OTLP " $2 " protobuf enum."
        print indent "# Concurrency: immutable."
      }
    }
    /^[[:space:]]*[A-Z][A-Z_0-9]* = [0-9]+$/ {
      # The plugin emits two Crystal names for each proto enum member.
      if (seen[enum_number, $3]++) $0 = $0 " # ameba:disable Lint/DuplicateEnumValue"
    }
    { print }
  ' > "$staging/$name.cr"
  mv "$staging/$name.cr" "$staging/$name.pb.cr"
done

crystal tool format "$staging"/*.pb.cr
for name in common resource trace trace_service; do
  mv "$staging/$name.pb.cr" "src/proto/$name.pb.cr"
done
