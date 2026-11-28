require "./spec_helper"

describe OpenTelemetry::Instrument::Counter do
  it "stores metadata and normalizes the lookup key" do
    counter = OpenTelemetry::Instrument::Counter.new("HTTP.Requests_2-total", "requests", Float64, "Completed requests")

    counter.name.should eq "HTTP.Requests_2-total"
    counter.key_name.should eq "http.requests_2-total"
    counter.kind.should eq "counter"
    counter.unit.should eq "requests"
    counter.description.should eq "Completed requests"
  end

  it "validates the instrument name and unit" do
    {"", "1requests", "requests per second", "requests\nother", "r" * 64}.each do |name|
      expect_raises(OpenTelemetry::Meter::InstrumentNameError) do
        OpenTelemetry::Instrument::Counter.new(name)
      end
    end

    expect_raises(OpenTelemetry::Meter::InstrumentUnitError) do
      OpenTelemetry::Instrument::Counter.new("requests", "u" * 64)
    end

    boundary = OpenTelemetry::Instrument::Counter.new("r" * 63, "u" * 63)
    boundary.name.size.should eq 63
    boundary.unit.size.should eq 63
  end

  it "accepts measurements without recording them yet" do
    counter = OpenTelemetry::Instrument::Counter.new("requests")
    counter.add(1_u64).should be_nil
    counter.add(2.5, labels: {"region" => "us"}).should be_nil
  end
end
