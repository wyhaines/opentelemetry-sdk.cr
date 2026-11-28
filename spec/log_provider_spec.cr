require "./spec_helper"

describe OpenTelemetry::LogProvider do
  it "creates SDK records with inherited or explicit exporters" do
    checkout_config do
      fallback = OpenTelemetry::Exporter.new(:null)
      override = OpenTelemetry::Exporter.new(:null)
      provider = OpenTelemetry::LogProvider.new(schema_url: "https://example.com/logs", exporter: fallback)

      record = provider.log
      record.should be_a OpenTelemetry::LogRecord
      record.schema_url.should eq provider.schema_url
      record.exporter.should eq fallback
      record.severity.should eq OpenTelemetry::LogRecord::Level::Unspecified

      record = provider.log(override)
      record.schema_url.should eq provider.schema_url
      record.exporter.should eq override
    end
  end

  it "yields the configured record and returns it" do
    checkout_config do
      provider = OpenTelemetry::LogProvider.new(schema_url: "https://example.com/logs")

      record = provider.log do |log|
        log.schema_url.should eq provider.schema_url
        log.body = "message"
      end
      record.body.should eq "message"
    end
  end
end
