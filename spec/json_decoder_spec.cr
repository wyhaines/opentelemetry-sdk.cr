require "./spec_helper"

private alias JsonDecoder = OpenTelemetry::Exporter::OTLP::JsonDecoder

describe JsonDecoder do
  it "reads partial success with rejectedSpans as a JSON number" do
    body = %q({"partialSuccess":{"rejectedSpans":9007199254740993,"errorMessage":"only some accepted"}})
    partial = JsonDecoder.decode_response(body).try(&.partial_success) || fail "expected partial success"
    partial.rejected_spans.should eq(9_007_199_254_740_993_i64)
    partial.error_message.should eq("only some accepted")
  end

  it "reads partial success with rejectedSpans as a decimal string" do
    body = %q({"partialSuccess":{"rejectedSpans":"9223372036854775807","errorMessage":"limit"}})
    partial = JsonDecoder.decode_response(IO::Memory.new(body)).try(&.partial_success) || fail "expected partial success"
    partial.rejected_spans.should eq(Int64::MAX)
    partial.error_message.should eq("limit")
  end

  it "reads integral exponent notation without float rounding" do
    {"9.007199254740993e15", %q("9.007199254740993e15"), "90071992547409930e-1"}.each do |value|
      body = %({"partialSuccess":{"rejectedSpans":#{value}}})
      partial = JsonDecoder.decode_response(body).try(&.partial_success) || fail "expected partial success"
      partial.rejected_spans.should eq(9_007_199_254_740_993_i64)
    end
  end

  it "recognizes full success and ignores unknown response fields" do
    response = JsonDecoder.decode_response("{}") || fail "expected full success"
    response.partial_success.should be_nil
    response = JsonDecoder.decode_response(%q({"partialSuccess":null,"future":true})) || fail "expected full success"
    response.partial_success.should be_nil
    body = %q({"partialSuccess":{"future":18446744073709551615}})
    partial = JsonDecoder.decode_response(body).try(&.partial_success) || fail "expected partial success"
    partial.rejected_spans.should be_nil
    partial.error_message.should be_nil
  end

  it "reads a google.rpc.Status message" do
    status = JsonDecoder.decode_status(%q({"message":"invalid spans"})) || fail "expected status"
    status.message.should eq("invalid spans")
    status.code.should be_nil
    status = JsonDecoder.decode_status(%q({"code":3,"message":"invalid spans","details":[]})) || fail "expected status"
    status.code.should eq(3)
    status.message.should eq("invalid spans")
  end

  it "returns no result for malformed responses and status messages" do
    ["{", "[]", "{} {}", %q({"partialSuccess":false}), %q({"partialSuccess":{"rejectedSpans":1.25}}),
     %q({"partialSuccess":{"rejectedSpans":"9223372036854775808"}}),
     %q({"partialSuccess":{"errorMessage":[]}})].each do |body|
      JsonDecoder.decode_response(body).should be_nil
    end
    ["", "null", %q({"message":42}), %q({"code":2147483648})].each do |body|
      JsonDecoder.decode_status(body).should be_nil
    end
  end
end
