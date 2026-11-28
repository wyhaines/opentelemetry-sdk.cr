require "./spec_helper"

describe OpenTelemetry::Exporter::Http, tags: ["Exporter::Http"] do
  it "decodes the declared charset when a parameter contains a quoted comma" do
    wire = IO::Memory.new("HTTP/1.1 200 OK\r\nContent-Type: text/plain; note=\"a,b\"; charset=iso-8859-1\r\nContent-Length: 4\r\n\r\ncaf\xE9")
    HTTP::Client::Response.from_io(wire).body.should eq "café"
  end

  it "uses the first of repeated Content-Type headers" do
    wire = IO::Memory.new("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=iso-8859-1\r\nContent-Type: application/json\r\nContent-Length: 4\r\n\r\ncaf\xE9")
    HTTP::Client::Response.from_io(wire).body.should eq "café"
  end

  it "uses the first of repeated Content-Type headers when the first is quoted" do
    wire = IO::Memory.new("HTTP/1.1 200 OK\r\nContent-Type: text/plain; note=\"a,\\\"b\"; charset=iso-8859-1\r\nContent-Type: application/json\r\nContent-Length: 4\r\n\r\ncaf\xE9")
    HTTP::Client::Response.from_io(wire).body.should eq "café"
  end

  it "can directly initialize the endpoint with a string" do
    uri = "http://localhost:4318/v1/traces"
    exporter = OpenTelemetry::Exporter::Http.new(uri)
    exporter.endpoint.to_s.should eq uri
  end

  it "can directly initialize the endpoint with a URI" do
    uri = URI.parse("http://localhost:4318/v1/traces")
    exporter = OpenTelemetry::Exporter::Http.new(uri)
    exporter.endpoint.to_s.should eq uri.to_s
  end

  it "can use block initialization and initialize the endpoint with a string" do
    uri = "http://localhost:4318/v1/traces"
    exporter = OpenTelemetry::Exporter::Http.new do |e|
      e.endpoint = uri
    end
    exporter.endpoint.to_s.should eq uri
  end

  it "can use block initialization and initialize the endpoint with a URI" do
    uri = URI.parse("http://localhost:4318/v1/traces")
    exporter = OpenTelemetry::Exporter::Http.new do |e|
      e.endpoint = uri
    end
    exporter.endpoint.to_s.should eq uri.to_s
  end

  it "sets up the tracing export location correctly, if given a string URL that lacks it" do
    uri = "http://localhost:4318"
    exporter = OpenTelemetry::Exporter::Http.new(uri)
    exporter.endpoint.to_s.should eq "http://localhost:4318/v1/traces"
  end

  it "sets up the tracing export location correctly, if given a string URI that lacks it" do
    uri = URI.parse("http://localhost:4318")
    exporter = OpenTelemetry::Exporter::Http.new(uri)
    exporter.endpoint.to_s.should eq "http://localhost:4318/v1/traces"
  end

  it "identifies the SDK and its version in the user agent" do
    exporter = OpenTelemetry::Exporter::Http.new
    exporter.user_agent.should eq "OpenTelemetry/Crystal #{OpenTelemetry::SDK::VERSION}"
  ensure
    exporter.try(&.do_reap)
  end
end
