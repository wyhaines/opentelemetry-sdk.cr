require "./spec_helper"
require "file/tempfile"

private alias Trace = OpenTelemetry::Proto::Trace::V1
private alias Collector = OpenTelemetry::Proto::Collector::Trace::V1
private alias Common = OpenTelemetry::Proto::Common::V1
private alias Resource = OpenTelemetry::Proto::Resource::V1::Resource

describe "OTLP v1.11.1 protobuf fields" do
  it "round-trips Span.flags at tag 16 and Link.flags at tag 6 as fixed32" do
    span = Trace::Span.new(flags: 0x301_u32, links: [Trace::Span::Link.new(flags: 0x202_u32)])
    wire = span.to_protobuf
    # Span.flags (wire 5), then Span.links containing Link.flags (wire 5).
    wire.to_slice.hexstring.should eq("8501010300006a053502020000")
    decoded = Trace::Span.from_protobuf(wire)
    decoded.flags.should eq(0x301_u32)
    decoded.links.try(&.first.flags).should eq(0x202_u32)
  end

  it "round-trips scope attributes and their dropped count at tags 3 and 4" do
    scope = Common::InstrumentationScope.new(
      attributes: [Common::KeyValue.new(key: "a", value: Common::AnyValue.new(bool_value: true))],
      dropped_attributes_count: 7_u32)
    wire = scope.to_protobuf
    wire.to_slice.hexstring.should eq("1a070a0161120210012007")
    decoded = Common::InstrumentationScope.from_protobuf(wire)
    attributes = decoded.attributes || fail "expected scope attributes"
    entry = attributes.first
    entry.key.should eq("a")
    entry.value.try(&.bool_value).should be_true
    decoded.dropped_attributes_count.should eq(7_u32)
  end

  it "round-trips Resource.entityRefs at tag 3" do
    entity = Common::EntityRef.new(schema_url: "schema", type: "host", id_keys: ["id"], description_keys: ["name"])
    wire = Resource.new(entity_refs: [entity]).to_protobuf
    wire.to_slice.hexstring.should eq("1a180a06736368656d611204686f73741a02696422046e616d65")
    entities = Resource.from_protobuf(wire).entity_refs || fail "expected resource entity refs"
    decoded = entities.first
    decoded.schema_url.should eq("schema")
    decoded.type.should eq("host")
    decoded.id_keys.should eq(["id"])
    decoded.description_keys.should eq(["name"])
  end

  it "round-trips the trace export partial success response" do
    response = Collector::ExportTraceServiceResponse.new(
      partial_success: Collector::ExportTracePartialSuccess.new(rejected_spans: 150_i64, error_message: "bad"))
    wire = response.to_protobuf
    wire.to_slice.hexstring.should eq("0a080896011203626164")
    decoded = Collector::ExportTraceServiceResponse.from_protobuf(wire).partial_success || fail "expected partial success"
    decoded.rejected_spans.should eq(150_i64)
    decoded.error_message.should eq("bad")
  end

  it "skips the legacy ResourceSpans field 1000" do
    wire = Bytes[0xc2, 0x3e, 0x00, 0x1a, 0x01, 0x61]
    decoded = Trace::ResourceSpans.from_protobuf(IO::Memory.new(wire))
    decoded.schema_url.should eq("a")
    decoded.to_protobuf.to_slice.hexstring.should eq("1a0161")
  end

  it "leaves the application namespace free for its own Google RPC status" do
    root = File.expand_path("..", __DIR__)
    File.tempfile("otel-status-namespace", ".cr") do |program|
      program.puts %(require "opentelemetry-sdk")
      program.puts %(module Google; module Rpc; class Status; end; end; end)
      program.flush
      output = IO::Memory.new
      args = ["build", "--threads", "2", "--no-codegen", program.path]
      run_spec_compiler(args, root, output, sdk_compiler_env(root)).success?.should be_true, output.to_s
    end
  end

  it "round-trips google.rpc.Status with opaque details at tag 3" do
    status = OpenTelemetry::Proto::Google::Rpc::Status.new(code: 3, message: "bad", details: [Bytes[0xff], Bytes[0, 1]])
    wire = status.to_protobuf
    wire.to_slice.hexstring.should eq("080312036261641a01ff1a020001")
    decoded = OpenTelemetry::Proto::Google::Rpc::Status.from_protobuf(wire)
    decoded.code.should eq(3)
    decoded.message.should eq("bad")
    decoded.details.should eq([Bytes[0xff], Bytes[0, 1]])
  end
end
