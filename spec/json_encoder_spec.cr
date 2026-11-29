require "./support/otlp"

private alias JsonEncoder = OpenTelemetry::Exporter::OTLP::JsonEncoder

private def parse_otlp_json(spans : Array(SDKTrace::SpanData)) : JSON::Any
  body = JsonEncoder.encode(spans) || fail "expected OTLP JSON"
  body.valid_encoding?.should be_true
  JSON.parse(body)
end

private def parse_otlp_span(span : SDKTrace::SpanData) : JSON::Any
  parse_otlp_json([span])["resourceSpans"][0]["scopeSpans"][0]["spans"][0]
end

describe JsonEncoder do
  it "groups resources and scopes with lowerCamelCase keys and both schema URLs" do
    resources = parse_otlp_json(otlp_batch)["resourceSpans"].as_a
    resources.map(&.["schemaUrl"].as_s).should eq(["https://example.org/resource/1", "https://example.org/resource/2"])
    resources.each do |resource|
      resource["resource"]["attributes"][0].should eq(JSON.parse(%q({"key":"service","value":{"stringValue":"shop"}})))
    end
    scopes = resources.first["scopeSpans"].as_a
    scopes.map(&.["schemaUrl"].as_s).should eq(["https://example.org/scope/1", "https://example.org/scope/1"])
    scopes.map(&.["scope"]["name"].as_s).should eq(["client", "client"])
    scopes.map(&.["scope"]["version"].as_s).should eq(["1.2", "1.2"])
    scopes.map(&.["scope"]["attributes"][0]["value"]["boolValue"].as_bool).should eq([true, false])
    scopes.map(&.["spans"].as_a.map(&.["name"].as_s)).should eq([["first", "same group"], ["different scope"]])
    resources.last["scopeSpans"][0]["spans"][0]["name"].should eq("different resource")
  end

  it "writes IDs as hex, enums as integers, timestamps as strings, and status as an object" do
    resources = parse_otlp_json(otlp_batch)["resourceSpans"].as_a
    span, ok = resources.first["scopeSpans"][0]["spans"].as_a
    span["traceId"].should eq("010203040506070890abcdef12345678")
    span["spanId"].should eq("1234567890abcdef")
    span["parentSpanId"].should eq("010203040506abcd")
    span["traceState"].should eq("vendor=value,other=state")
    span["flags"].as_i.should eq(0x383)
    span["kind"].as_i.should eq(2)
    span["startTimeUnixNano"].should eq("1700000000123456789")
    span["endTimeUnixNano"].should eq("1700000000123456791")
    span["droppedAttributesCount"].as_i.should eq(4)
    span["droppedEventsCount"].as_i.should eq(5)
    span["droppedLinksCount"].as_i.should eq(6)
    span["status"].should eq(JSON.parse(%q({"code":2,"message":"bad input"})))
    ok["status"].should eq(JSON.parse(%q({"code":1})))
    ok["flags"].as_i.should eq(0x183)

    span["events"][0].should eq(JSON.parse(<<-JSON))
      {"name":"event","timeUnixNano":"1700000000123456790","attributes":[{"key":"count","value":{"intValue":"7"}}],"droppedAttributesCount":2}
      JSON
    span["links"][0].should eq(JSON.parse(<<-JSON))
      {"traceId":"010203040506070890abcdef12345678","spanId":"010203040506abcd","traceState":"vendor=parent","flags":769,"attributes":[{"key":"rel","value":{"stringValue":"follows"}}],"droppedAttributesCount":3}
      JSON
    span["links"][1]["flags"].as_i.should eq(0x183)
  end

  it "omits defaults while preserving AnyValue oneof selections and nested data" do
    output = parse_otlp_json([otlp_span(detailed: true)])
    values = output["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["attributes"].as_a.to_h do |attribute|
      {attribute["key"].as_s, attribute["value"]}
    end
    values.should eq(JSON.parse(<<-JSON).as_h)
      {
        "empty": {}, "false": {"boolValue":false}, "zero": {"intValue":"0"},
        "min": {"intValue":"-9223372036854775808"}, "max": {"intValue":"9223372036854775807"},
        "double": {"doubleValue":1.25}, "zero-double": {"doubleValue":0.0},
        "nan": {"doubleValue":"NaN"}, "infinity": {"doubleValue":"Infinity"},
        "negative-infinity": {"doubleValue":"-Infinity"}, "string": {"stringValue":""},
        "bytes": {"bytesValue":"AP8="}, "empty-bytes": {"bytesValue":""},
        "array": {"arrayValue":{"values":[{},{"stringValue":"text"},{"kvlistValue":{"values":[{"key":"number","value":{"intValue":"42"}}]}}]}},
        "empty-array": {"arrayValue":{}}, "map": {"kvlistValue":{"values":[{"key":"key","value":{"boolValue":true}}]}},
        "empty-map": {"kvlistValue":{}}
      }
      JSON

    empty_resource = parse_otlp_json([otlp_span(start_time: Time.unix(0))])["resourceSpans"][0]
    empty_resource.as_h.keys.should eq(["resource", "scopeSpans"])
    empty_resource["resource"].as_h.should be_empty
    scope = empty_resource["scopeSpans"][0]
    scope.as_h.keys.should eq(["scope", "spans"])
    scope["scope"].as_h.keys.should eq(["name"])
    scope["spans"][0].as_h.keys.should eq(["traceId", "spanId", "flags", "name", "kind", "endTimeUnixNano"])
    JsonEncoder.encode([] of SDKTrace::SpanData).should eq("{}")
  end

  it "supports unsigned fixed64 timestamps past the signed 64-bit range" do
    output = parse_otlp_json([otlp_span(start_time: Time.unix(9_223_372_037))])
    output["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["startTimeUnixNano"].should eq("9223372037000000000")
  end

  it "base64 encodes the original bytes of invalid UTF-8 attribute strings" do
    attributes = Attributes.from({bad: OTLP_INVALID_UTF8, good: "café"})
    bad, good = parse_otlp_span(otlp_span(attributes: attributes))["attributes"].as_a
    bad["value"].should eq(JSON.parse(%q({"bytesValue":"Yf9i"})))
    good["value"].should eq(JSON.parse(%q({"stringValue":"café"})))
  end

  it "base64 encodes invalid UTF-8 values nested in arrays and maps and scrubs map keys" do
    invalid = OTLP_INVALID_UTF8
    attributes = Attributes.from({nested: [invalid, {invalid => invalid}]})
    array = parse_otlp_span(otlp_span(attributes: attributes))["attributes"][0]["value"]["arrayValue"]["values"]
    array[0].should eq(JSON.parse(%q({"bytesValue":"Yf9i"})))
    array[1]["kvlistValue"]["values"][0].should eq(JSON.parse(%q({"key":"a�b","value":{"bytesValue":"Yf9i"}})))
  end

  it "scrubs invalid UTF-8 in span names" do
    parse_otlp_span(otlp_span(OTLP_INVALID_UTF8))["name"].should eq("a�b")
  end

  it "preserves the first attribute when UTF-8 key repair creates a duplicate" do
    invalid = OTLP_INVALID_UTF8
    repaired = invalid.scrub
    request = OpenTelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest
    codec = OpenTelemetry::Exporter::OTLP::ProtoEncoder

    [[invalid, repaired], [repaired, invalid]].each do |keys|
      attributes = Attributes.from({keys[0] => "first", keys[1] => "second"})
      span = otlp_span(attributes: attributes)
      json = parse_otlp_span(span)["attributes"].as_a
      json.map { |entry| {entry["key"].as_s, entry["value"]["stringValue"].as_s} }.should eq([{repaired, "first"}])

      wire = codec.encode([span]) || fail "expected OTLP protobuf"
      group = request.from_protobuf(IO::Memory.new(wire)).resource_spans.try(&.first)
      entries = group.try(&.scope_spans).try(&.first.spans).try(&.first.attributes) || fail "expected attributes in OTLP protobuf"
      entries.map { |entry| {entry.key, entry.value.try(&.string_value)} }.should eq([{repaired, "first"}])
    end
  end

  it "scrubs invalid UTF-8 in attribute keys" do
    attributes = Attributes.from({OTLP_INVALID_UTF8 => "value"})
    parse_otlp_span(otlp_span(attributes: attributes))["attributes"][0]["key"].should eq("a�b")
  end

  it "scrubs invalid UTF-8 in event names" do
    span = parse_otlp_span(otlp_span(detailed: true, event_name: OTLP_INVALID_UTF8))
    span["events"][0]["name"].should eq("a�b")
  end

  it "scrubs invalid UTF-8 in status descriptions" do
    span = parse_otlp_span(otlp_span(status: APITrace::Status.error(OTLP_INVALID_UTF8)))
    span["status"]["message"].should eq("a�b")
  end

  it "scrubs invalid UTF-8 in scope and resource strings" do
    invalid = OTLP_INVALID_UTF8
    resource = SDK::Resources::Resource.create({invalid => invalid}, schema_url: invalid)
    scope = OpenTelemetry::InstrumentationScope.new(invalid, version: invalid, schema_url: invalid, attributes: {invalid => invalid})
    group = parse_otlp_json([otlp_span(resource: resource, scope: scope)])["resourceSpans"][0]
    group["schemaUrl"].should eq("a�b")
    scope_group = group["scopeSpans"][0]
    scope_group["schemaUrl"].should eq("a�b")
    scope_group["scope"]["name"].should eq("a�b")
    scope_group["scope"]["version"].should eq("a�b")
    [group["resource"], scope_group["scope"]].each do |entry|
      entry["attributes"][0].should eq(JSON.parse(%q({"key":"a�b","value":{"bytesValue":"Yf9i"}})))
    end
  end

  it "scrubs invalid UTF-8 in span and link tracestate" do
    trace_state = APITrace::TraceState.otlp_spec_state(OTLP_INVALID_UTF8)
    span = parse_otlp_span(otlp_span(detailed: true, trace_state: trace_state))
    span["traceState"].should eq("vendor=a�b")
    span["links"][1]["traceState"].should eq("vendor=a�b")
  end

  it "keeps encodable spans in a mixed batch and reports the number dropped" do
    bad_resource = SDK::Resources::Resource.create({service: "bad"})
    nested = OpenTelemetry::AnyValue.new("leaf")
    40.times { nested = OpenTelemetry::AnyValue.new([nested]) }
    spans = [
      otlp_span("café"),
      otlp_span("bad timestamp", start_time: Time.unix(-1)),
      otlp_span(OTLP_INVALID_UTF8),
      otlp_span("too deeply nested", resource: bad_resource, attributes: Attributes.from({nested: nested})),
      otlp_span("last"),
    ]
    diagnostics = collect_diagnostics do
      resources = parse_otlp_json(spans)["resourceSpans"].as_a
      resources.size.should eq(1)
      resources.first["scopeSpans"][0]["spans"].as_a.map(&.["name"].as_s).should eq(["café", "a�b", "last"])
    end
    diagnostics.size.should eq(1)
    diagnostics.first[0].should be_a(OverflowError)
    diagnostics.first[1].should eq("Dropped 2 spans while encoding OTLP JSON")
  end

  it "returns no body when all spans fail to encode" do
    diagnostics = collect_diagnostics do
      JsonEncoder.encode([otlp_span(start_time: Time.unix(-1))]).should be_nil
    end
    diagnostics.size.should eq(1)
    diagnostics.first[0].should be_a(OverflowError)
    diagnostics.first[1].should eq("Dropped 1 span while encoding OTLP JSON")
  end
end
