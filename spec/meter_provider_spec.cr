require "./spec_helper"

describe OpenTelemetry::MeterProvider do
  it "creates meters with inherited or explicit settings" do
    checkout_config do
      fallback = OpenTelemetry::Exporter.new(:null)
      override = OpenTelemetry::Exporter.new(:null)
      provider = OpenTelemetry::MeterProvider.new(
        service_name: "provider",
        service_version: "1.0",
        schema_url: "https://example.com/metrics",
        exporter: fallback)

      inherited = provider.meter
      inherited.provider.should eq provider
      inherited.service_name.should eq "provider"
      inherited.service_version.should eq "1.0"
      inherited.schema_url.should eq "https://example.com/metrics"
      inherited.exporter.should eq fallback

      customized = provider.meter("override", "2.0", "https://example.com/override", override)
      customized.provider.should eq provider
      customized.service_name.should eq "override"
      customized.service_version.should eq "2.0"
      customized.schema_url.should eq "https://example.com/override"
      customized.exporter.should eq override

      OpenTelemetry::Meter.new(provider: provider).service_name.should eq "provider"
      OpenTelemetry::Meter.new.provider.should be_a OpenTelemetry::MeterProvider
    end
  end

  it "yields the configured meter and returns it" do
    checkout_config do
      provider = OpenTelemetry::MeterProvider.new(service_name: "provider")

      meter = provider.meter do |configured|
        configured.provider.should eq provider
        configured.service_name.should eq "provider"
        configured.meter_name = "requests"
      end
      meter.meter_name.should eq "requests"
    end
  end

  it "updates the meter settings when replacing its provider" do
    checkout_config do
      original = OpenTelemetry::MeterProvider.new(service_name: "original")
      exporter = OpenTelemetry::Exporter.new(:null)
      replacement = OpenTelemetry::MeterProvider.new(
        service_name: "worker",
        service_version: "2",
        schema_url: "https://example.com/metrics",
        exporter: exporter
      )
      meter = original.meter

      meter.provider = replacement

      meter.provider.should be replacement
      meter.service_name.should eq "worker"
      meter.service_version.should eq "2"
      meter.schema_url.should eq "https://example.com/metrics"
      meter.exporter.should be exporter
    end
  end
end
