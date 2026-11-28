require "./spec_helper"

describe OpenTelemetry::Propagation::TextMapGetter do
  it "enumerates carrier keys using the same module as get" do
    carrier = {"traceparent" => "parent", "tracestate" => "state"}
    keys = OpenTelemetry::Propagation::TextMapGetter.keys(carrier)
    keys.should eq ["traceparent", "tracestate"]
    keys.map { |key| OpenTelemetry::Propagation::TextMapGetter.get(carrier, key) }.should eq ["parent", "state"]
  end
end
