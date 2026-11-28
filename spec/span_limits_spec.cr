require "./spec_helper"

describe SDKTrace::SpanLimits do
  it "uses the SDK defaults" do
    limits = SDKTrace::SpanLimits.new
    limits.attribute_count_limit.should eq(128)
    limits.attribute_value_length_limit.should be_nil
    limits.attribute_value_depth_limit.should eq(64)
    limits.event_count_limit.should eq(128)
    limits.link_count_limit.should eq(128)
    limits.attribute_per_event_count_limit.should eq(128)
    limits.attribute_per_link_count_limit.should eq(128)
  end

  it "reads model-specific settings above general ones and preserves zero" do
    limits = SDKTrace::SpanLimits.from_env({
      "OTEL_ATTRIBUTE_COUNT_LIMIT"             => "4",
      "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT"        => "0",
      "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT"      => "3",
      "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "5",
      "OTEL_SPAN_EVENT_COUNT_LIMIT"            => "6",
      "OTEL_SPAN_LINK_COUNT_LIMIT"             => "7",
      "OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT"       => "8",
      "OTEL_LINK_ATTRIBUTE_COUNT_LIMIT"        => "9",
    })
    limits.attribute_count_limit.should eq(0)
    limits.attribute_value_length_limit.should eq(5)
    limits.event_count_limit.should eq(6)
    limits.link_count_limit.should eq(7)
    limits.attribute_per_event_count_limit.should eq(8)
    limits.attribute_per_link_count_limit.should eq(9)
  end

  it "falls back to valid general settings and then to the supplied base" do
    base = SDKTrace::SpanLimits.new(attribute_count_limit: 10, attribute_value_length_limit: 9,
      attribute_value_depth_limit: 7, event_count_limit: 5)
    diagnostics = collect_diagnostics do
      limits = SDKTrace::SpanLimits.from_env({
        "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT"        => "-1",
        "OTEL_ATTRIBUTE_COUNT_LIMIT"             => "3",
        "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT" => "",
        "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT"      => "2147483648",
      }, base)
      limits.attribute_count_limit.should eq(3)
      limits.attribute_value_length_limit.should eq(9)
      limits.attribute_value_depth_limit.should eq(7)
      limits.event_count_limit.should eq(5)
    end
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn, Log::Severity::Warn])
  end
end
