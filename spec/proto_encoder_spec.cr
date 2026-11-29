require "./support/otlp"

private alias ProtoEncoder = OpenTelemetry::Exporter::OTLP::ProtoEncoder
private alias Request = OpenTelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest

private alias Trace = OpenTelemetry::Proto::Trace::V1

private def otlp_bytes(spans : Array(SDKTrace::SpanData)) : Bytes
  ProtoEncoder.encode(spans) || fail "expected OTLP protobuf bytes"
end

private def decode_otlp_resources(wire : Bytes) : Array(Trace::ResourceSpans)
  Request.from_protobuf(IO::Memory.new(wire)).resource_spans || fail "expected resource spans"
end

private def otlp_scopes(resource : Trace::ResourceSpans) : Array(Trace::ScopeSpans)
  resource.scope_spans || fail "expected scope spans"
end

private def otlp_spans(scope : Trace::ScopeSpans) : Array(Trace::Span)
  scope.spans || fail "expected spans"
end

describe ProtoEncoder do
  it "groups spans by equal resources and scopes, with schema URLs and attributes" do
    resources = decode_otlp_resources(otlp_bytes(otlp_batch))
    resources.map(&.schema_url).should eq(["https://example.org/resource/1", "https://example.org/resource/2"])
    resources.each do |group|
      attributes = group.resource.try(&.attributes) || fail "expected resource attributes"
      attribute = attributes.first
      attribute.key.should eq("service")
      attribute.value.try(&.string_value).should eq("shop")
    end
    scopes = otlp_scopes(resources.first)
    scopes.map(&.spans.try(&.map(&.name))).should eq([["first", "same group"], ["different scope"]])
    scopes.map(&.schema_url).should eq(["https://example.org/scope/1", "https://example.org/scope/1"])
    scopes.map(&.scope.try(&.name)).should eq(["client", "client"])
    scopes.map(&.scope.try(&.version)).should eq(["1.2", "1.2"])
    features = scopes.map do |scope|
      scope.scope.try(&.attributes).try(&.first.value).try(&.bool_value)
    end
    features.should eq([true, false])
    (scopes.first.scope.try(&.dropped_attributes_count) || 0).should eq(0)
    otlp_spans(otlp_scopes(resources.last).first).map(&.name).should eq(["different resource"])
  end

  it "maps IDs, flags, state, time, status, drop counts, events, and links" do
    resources = decode_otlp_resources(otlp_bytes(otlp_batch))
    span, ok = otlp_spans(otlp_scopes(resources.first).first)
    span.trace_id.try(&.hexstring).should eq("010203040506070890abcdef12345678")
    span.span_id.try(&.hexstring).should eq("1234567890abcdef")
    span.parent_span_id.try(&.hexstring).should eq("010203040506abcd")
    span.flags.should eq(0x383_u32)
    span.trace_state.should eq("vendor=value,other=state")
    span.kind.try(&.value).should eq(2)
    span.start_time_unix_nano.should eq(1_700_000_000_123_456_789_u64)
    span.end_time_unix_nano.should eq(1_700_000_000_123_456_791_u64)
    span.dropped_attributes_count.should eq(4_u32)
    span.dropped_events_count.should eq(5_u32)
    span.dropped_links_count.should eq(6_u32)
    span.status.try(&.code).try(&.value).should eq(2)
    span.status.try(&.message).should eq("bad input")
    ok.status.try(&.code).try(&.value).should eq(1)
    ok.status.try(&.message).should be_nil
    ok.parent_span_id.should be_nil
    ok.trace_state.should be_nil
    ok.flags.should eq(0x183_u32)
    otlp_spans(otlp_scopes(resources.last).first).first.status.should be_nil

    events = span.events || fail "expected span events"
    event = events.first
    event.name.should eq("event")
    event.time_unix_nano.should eq(1_700_000_000_123_456_790_u64)
    event.dropped_attributes_count.should eq(2_u32)
    event.attributes.try(&.first.value).try(&.int_value).should eq(7_i64)

    links = span.links || fail "expected span links"
    remote, local = links
    remote.trace_id.should eq(span.trace_id)
    remote.span_id.should eq(span.parent_span_id)
    remote.trace_state.should eq("vendor=parent")
    remote.flags.should eq(0x301_u32)
    remote.dropped_attributes_count.should eq(3_u32)
    remote.attributes.try(&.first.value).try(&.string_value).should eq("follows")
    local.flags.should eq(0x183_u32)
  end

  it "preserves every AnyValue case and explicitly selected defaults" do
    wire = otlp_bytes([otlp_span(detailed: true)])
    resource = decode_otlp_resources(wire).first
    span = otlp_spans(otlp_scopes(resource).first).first
    attributes = span.attributes || fail "expected span attributes"
    values = attributes.to_h do |entry|
      {entry.key, entry.value || fail "expected an AnyValue"}
    end
    values["empty"].to_protobuf.to_slice.should be_empty
    values["false"].bool_value.should be_false
    values["zero"].int_value.should eq(0_i64)
    # protobuf.cr 2.3.1 misreads negative int64. Check the signed varint directly.
    wire.hexstring.should contain("4a120a036d696e120b1880808080808080808001")
    values["max"].int_value.should eq(Int64::MAX)
    values["double"].double_value.should eq(1.25)
    values["zero-double"].double_value.should eq(0.0)
    values["nan"].double_value.try(&.nan?).should be_true
    values["infinity"].double_value.should eq(Float64::INFINITY)
    values["negative-infinity"].double_value.should eq(-Float64::INFINITY)
    values["string"].string_value.should eq("")
    values["bytes"].bytes_value.should eq(Bytes[0, 255])
    values["empty-bytes"].bytes_value.should eq(Bytes.empty)
    array = values["array"].array_value.try(&.values) || fail "expected array values"
    array[0].to_protobuf.to_slice.should be_empty
    array[1].string_value.should eq("text")
    map = array[2].kvlist_value.try(&.values) || fail "expected nested map values"
    entry = map.first
    entry.key.should eq("number")
    entry.value.try(&.int_value).should eq(42_i64)
    values["map"].kvlist_value.try(&.values).try(&.first.value).try(&.bool_value).should be_true
    values["empty-array"].array_value.should_not be_nil
    values["empty-map"].kvlist_value.should_not be_nil
  end

  it "reports unrepresentable timestamps and returns no body" do
    diagnostics = collect_diagnostics do
      ProtoEncoder.encode([otlp_span(start_time: Time.unix(-1))]).should be_nil
    end
    diagnostics.size.should eq(1)
    diagnostics.first[0].should be_a(OverflowError)
  end
end
