require "./support/otlp"

private alias JsonEncoder = OpenTelemetry::Exporter::OTLP::JsonEncoder

private def parse_otlp_json(spans : Array(SDKTrace::SpanData)) : JSON::Any
  JSON.parse(JsonEncoder.encode(spans) || fail "expected OTLP JSON")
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

  it "reports unrepresentable timestamps and returns no body" do
    diagnostics = collect_diagnostics do
      JsonEncoder.encode([otlp_span(start_time: Time.unix(-1))]).should be_nil
    end
    diagnostics.size.should eq(1)
    diagnostics.first[0].should be_a(OverflowError)
  end
end
