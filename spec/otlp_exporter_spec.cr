require "./spec_helper"
require "./support/otlp"
require "file_utils"

private alias OTLPExporter = OpenTelemetry::Exporter::OTLP
private alias OTLPResult = SDKTrace::ExportResult
private alias OTLPResponse = OpenTelemetry::Proto::Collector::Trace::V1::ExportTraceServiceResponse
private alias OTLPPartial = OpenTelemetry::Proto::Collector::Trace::V1::ExportTracePartialSuccess
private alias OTLPRequest = OpenTelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest

private module OTLPExportFixture
  EMPTY_ENV = {} of String => String
  GUARDED   = 7.seconds
  HOOK      = Channel(Bool).new(1)

  def self.collector(&)
    listener = TCPServer.new("127.0.0.1", 0)
    listener.read_timeout = GUARDED
    yield listener
  ensure
    listener.try &.close
  end

  def self.endpoint(listener, scheme = "http") : String
    "#{scheme}://127.0.0.1:#{listener.local_address.port}/v1/traces"
  end

  def self.serve(&script : ->) : Channel(Exception?)
    done = Channel(Exception?).new(1)
    spawn do
      error = begin
        script.call
        nil
      rescue ex
        ex
      end
      done.send(error)
    end
    done
  end

  def self.event(channel : Channel(T)) : T forall T
    select
    when value = channel.receive
      value
    when timeout(GUARDED)
      raise "Timed out waiting for the OTLP fixture"
    end
  end

  def self.finish(done : Channel(Exception?)) : Nil
    if error = event(done)
      raise error
    end
  end

  def self.accept(listener : TCPServer, &)
    socket = listener.accept
    socket.read_timeout = GUARDED
    socket.write_timeout = GUARDED
    yield socket
  ensure
    socket.try &.close
  end

  def self.request(io : IO) : {HTTP::Request, String}
    line = io.gets(chomp: true) || raise "Expected an OTLP request"
    method, path, version = line.split(' ', 3)
    HTTP.parse_headers_and_body(io, decompress: false) do |headers, body|
      return {HTTP::Request.new(method, path, headers, body, version: version), body.try(&.gets_to_end) || ""}
    end
    raise "Expected complete OTLP request headers"
  end

  def self.span_name(request : OTLPRequest) : String?
    request.resource_spans.try(&.first.scope_spans).try(&.first.spans).try(&.first.name)
  end

  def self.reply(io : IO, status = 200, body = "", headers = HTTP::Headers.new) : Nil
    HTTP::Client::Response.new(status, body, headers).to_io(io)
    io.flush
  end

  def self.export(exporter, name = "span", timeout = 5.seconds) : OTLPResult
    exporter.export([otlp_span(name)], SDK::Deadline.from_timeout(timeout))
  end

  def self.defaults(listener : TCPServer, **options) : OTLPExporter
    OTLPExporter.new(**options, endpoint: endpoint(listener), env: EMPTY_ENV)
  end

  # Emit bytes on successive I/O timeouts and stop when the exporter closes.
  def self.trickle(socket : TCPSocket, started : Channel(Nil)) : Nil
    socket.read_timeout = 35.milliseconds
    started.send(nil)
    140.times do
      expect_closed(socket)
      return
    rescue IO::TimeoutError
      socket << 'x'
      socket.flush
    end
    raise "The exporter kept the trickling socket open"
  rescue ex : IO::Error
    raise ex unless peer_closed?(ex)
  end

  def self.expect_closed(io : IO) : Nil
    io.read_byte.should be_nil
  rescue ex : IO::Error
    raise ex unless peer_closed?(ex)
  end

  private def self.peer_closed?(error : IO::Error) : Bool
    error.os_error.in?(Errno::ECONNRESET, Errno::EPIPE, WinError::WSAECONNRESET, WinError::WSAECONNABORTED)
  end

  {% unless flag?(:without_openssl) %}
    def self.with_tls(&)
      directory = File.tempname("otel-wp5-tls")
      Dir.mkdir(directory)
      cert = File.join(directory, "cert.pem")
      key = File.join(directory, "key.pem")
      output = IO::Memory.new
      status = Process.run("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                                       "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
                                       "-keyout", key, "-out", cert], output: output, error: output)
      status.success?.should be_true, output.to_s
      tls = OpenSSL::SSL::Context::Server.new
      tls.certificate_chain = cert
      tls.private_key = key
      tls.ca_certificates = cert
      tls.verify_mode = OpenSSL::SSL::VerifyMode::PEER | OpenSSL::SSL::VerifyMode::FAIL_IF_NO_PEER_CERT
      yield tls, cert, key
    ensure
      FileUtils.rm_rf(directory) if directory
    end
  {% end %}
end

private alias Collector = OTLPExportFixture

class HTTP::Client
  def_around_exec do |request|
    if request.headers["X-OTLP-Spec-Hook"]? == "observe"
      Collector::HOOK.send(OpenTelemetry::Context.current.instrumentation_suppressed?)
    end
    yield request
  end
end

private class RefusedOTLPConnection < OTLPExporter
  getter lookups = Atomic(Int32).new(0)

  def initialize(port : Int32, @refused_port : Int32)
    super(endpoint: "http://retry-otlp.test:#{port}/v1/traces", env: Collector::EMPTY_ENV)
  end

  protected def lookup_addresses(host : String, port : Int32) : Array(Socket::IPAddress)
    destination = @lookups.add(1) == 0 ? @refused_port : port
    [Socket::IPAddress.new("127.0.0.1", destination)]
  end
end

describe OTLPExporter do
  it "appends the trace path to a generic host endpoint (OTLP example 1)" do
    Collector.collector do |listener|
      base = "http://localhost:#{listener.local_address.port}"
      exporter = OTLPExporter.new(env: {"OTEL_EXPORTER_OTLP_ENDPOINT" => base})
      exporter.endpoint.to_s.should eq("#{base}/v1/traces")
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          request, body = Collector.request(socket)
          request.method.should eq("POST")
          request.version.should eq("HTTP/1.1")
          request.resource.should eq("/v1/traces")
          # A real collector can decode the default protobuf request.
          decoded = OTLPRequest.from_protobuf(IO::Memory.new(body))
          Collector.span_name(decoded).should eq("span")
          Collector.reply(socket)
        end
      end
      Collector.export(exporter).should eq(OTLPResult::Success)
      Collector.finish(done)
      exporter.shutdown.should eq(SDK::Result::Success)
    end
  end

  it "uses the root for a pathless trace endpoint (OTLP example 2)" do
    Collector.collector do |listener|
      endpoint = "http://127.0.0.1:#{listener.local_address.port}"
      exporter = OTLPExporter.new(env: {"OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => endpoint,
                                        "OTEL_EXPORTER_OTLP_ENDPOINT"        => "http://unused.invalid/base"})
      exporter.endpoint.to_s.should eq("#{endpoint}/")
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)[0].resource.should eq("/")
          Collector.reply(socket)
        end
      end
      Collector.export(exporter).should eq(OTLPResult::Success)
      Collector.finish(done)
      exporter.shutdown
    end
  end

  it "appends the trace path after a generic base path (OTLP example 3)" do
    Collector.collector do |listener|
      host = "http://127.0.0.1:#{listener.local_address.port}"
      done = Collector.serve do
        ["/mycollector/", "/mycollector"].each do
          Collector.accept(listener) do |socket|
            Collector.request(socket)[0].resource.should eq("/mycollector/v1/traces")
            Collector.reply(socket)
          end
        end
      end
      ["/mycollector/", "/mycollector"].each do |path|
        exporter = OTLPExporter.new(env: {"OTEL_EXPORTER_OTLP_ENDPOINT" => "#{host}#{path}"})
        exporter.endpoint.path.should eq("/mycollector/v1/traces")
        Collector.export(exporter).should eq(OTLPResult::Success)
        exporter.shutdown
      end
      Collector.finish(done)
    end
  end

  it "prefers code endpoints, preserves escaped paths and query, and ignores URL credentials" do
    Collector.collector do |listener|
      uri = URI.parse("http://user:password@127.0.0.1:#{listener.local_address.port}/custom%2Ftraces?tenant=a%2Fb&mode=trace#fragment")
      exporter = OTLPExporter.new(endpoint: uri, env: {"OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "http://unused.invalid"})
      uri.path = "/changed"
      exporter.endpoint.path = "/also-changed"
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          request = Collector.request(socket)[0]
          request.resource.should eq("/custom%2Ftraces?tenant=a%2Fb&mode=trace")
          request.headers.has_key?("Authorization").should be_false
          Collector.reply(socket)
        end
      end
      Collector.export(exporter).should eq(OTLPResult::Success)
      Collector.finish(done)
      exporter.shutdown
    end
  end

  it "warns once for a trace endpoint with request-line bytes in its query" do
    ["\r", "\n", " ", "\0", "\u007f"].each do |byte|
      uri = URI.parse("http://127.0.0.1:4318/custom")
      uri.query = "key=#{byte}value"
      diagnostics = collect_diagnostics do
        OTLPExporter.new(env: {"OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => uri.to_s}).endpoint.path.should eq("/v1/traces")
      end
      diagnostics.map(&.[2]).should eq([Log::Severity::Warn])
    end
  end

  it "resolves OTLP configuration once with code, signal, generic, and default precedence" do
    OTLPExporter.new(env: Collector::EMPTY_ENV).endpoint.to_s.should eq("http://localhost:4318/v1/traces")
    env = {
      "OTEL_EXPORTER_OTLP_PROTOCOL"           => "http/protobuf",
      "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL"    => "HTTP/JSON",
      "OTEL_EXPORTER_OTLP_COMPRESSION"        => "gzip",
      "OTEL_EXPORTER_OTLP_TRACES_COMPRESSION" => "NONE",
      "OTEL_EXPORTER_OTLP_TIMEOUT"            => "9000",
      "OTEL_EXPORTER_OTLP_TRACES_TIMEOUT"     => "0",
    }
    exporter = OTLPExporter.new(env: env)
    exporter.protocol.should eq(OTLPExporter::Protocol::HttpJson)
    exporter.compression.should eq(OTLPExporter::Compression::None)
    exporter.timeout.should eq(Time::Span.zero)
    env["OTEL_EXPORTER_OTLP_TRACES_TIMEOUT"] = "-1"
    exporter.timeout.should eq(Time::Span.zero)
    diagnostics = collect_diagnostics do
      OTLPExporter.new(env: env).timeout.should eq(9.seconds)
      explicit = OTLPExporter.new(protocol: OTLPExporter::Protocol::HttpProtobuf, compression: OTLPExporter::Compression::Gzip, timeout: 20.seconds, env: env)
      explicit.protocol.should eq(OTLPExporter::Protocol::HttpProtobuf)
      explicit.compression.should eq(OTLPExporter::Compression::Gzip)
      explicit.timeout.should eq(20.seconds)
      OTLPExporter.new(env: {"OTEL_EXPORTER_OTLP_PROTOCOL" => "grpc"}).protocol.should eq(OTLPExporter::Protocol::HttpProtobuf)
    end
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn, Log::Severity::Warn])
    diagnostics[1][1].to_s.should contain("grpc is not supported")
    OTLPExporter.new(env: Collector::EMPTY_ENV).timeout.should eq(10.seconds)
  end

  it "replaces generic headers with signal headers and warns once per malformed member" do
    Collector.collector do |listener|
      env = {
        "OTEL_EXPORTER_OTLP_HEADERS"        => "X-Generic=generic",
        "OTEL_EXPORTER_OTLP_TRACES_HEADERS" => "  X%2DToken \t= a%2Cb==+c  ,bad,=empty,X-Bad=%ZZ,X-Name%0A=oops,X-Empty=",
      }
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          headers = Collector.request(socket)[0].headers
          headers["X-Token"].should eq("a,b==+c")
          headers["X-Empty"].should eq("")
          headers.has_key?("X-Generic").should be_false
          headers.has_key?("X-Bad").should be_false
          Collector.reply(socket)
        end
      end
      diagnostics = collect_diagnostics do
        exporter = OTLPExporter.new(endpoint: Collector.endpoint(listener), env: env)
        Collector.export(exporter).should eq(OTLPResult::Success)
        exporter.shutdown
      end
      Collector.finish(done)
      diagnostics.size.should eq(4)
      diagnostics.map(&.[2]).should eq([Log::Severity::Warn] * 4)
    end
  end

  it "keeps malformed header credentials out of diagnostics" do
    diagnostics = collect_diagnostics do
      OTLPExporter.new(env: {
        "OTEL_EXPORTER_OTLP_TRACES_HEADERS" => "Authorization=secret%ZZ",
        "OTEL_EXPORTER_OTLP_HEADERS"        => "Authorization=ignored",
      })
      OTLPExporter.new(env: {"OTEL_EXPORTER_OTLP_HEADERS" => "Authorization=secret#{OTLP_INVALID_UTF8}"})
    end
    diagnostics.size.should eq(2)
    diagnostics.first[1].to_s.should contain("Authorization")
    diagnostics.each do |error, message, severity|
      error.should be_nil
      message.to_s.should_not contain("secret")
      severity.warn?.should be_true
    end
  end

  it "uses generic headers for empty signal headers and lets code replace environment headers" do
    Collector.collector do |listener|
      env = {"OTEL_EXPORTER_OTLP_HEADERS" => "X-Generic=yes", "OTEL_EXPORTER_OTLP_TRACES_HEADERS" => ""}
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)[0].headers["X-Generic"].should eq("yes")
          Collector.reply(socket)
        end
        Collector.accept(listener) do |socket|
          headers = Collector.request(socket)[0].headers
          headers.has_key?("X-Generic").should be_false
          headers["X-Code"].should eq("code")
          Collector.reply(socket)
        end
      end
      exporter = OTLPExporter.new(endpoint: Collector.endpoint(listener), env: env)
      Collector.export(exporter).should eq(OTLPResult::Success)
      exporter.shutdown
      exporter = OTLPExporter.new(endpoint: Collector.endpoint(listener), env: env, headers: {"X-Code" => "code"})
      Collector.export(exporter).should eq(OTLPResult::Success)
      exporter.shutdown
      Collector.finish(done)
    end
  end

  it "sets reserved headers and sends identity plus the default and product User-Agent" do
    Collector.collector do |listener|
      reserved = {"cONTENT-TYPE" => "text/plain", "content-encoding" => "br", "CONTENT-LENGTH" => "1",
                  "hOSt" => "wrong.example", "user-agent" => "wrong", "ACCEPT-ENCODING" => "gzip",
                  "Transfer-Encoding" => "chunked"}
      done = Collector.serve do
        [nil, "Distribution/3.1"].each do |product|
          Collector.accept(listener) do |socket|
            request, body = Collector.request(socket)
            request.headers["Content-Type"].should eq("application/x-protobuf")
            request.headers["Accept-Encoding"].should eq("identity")
            request.headers.has_key?("Content-Encoding").should be_false
            request.headers.has_key?("Transfer-Encoding").should be_false
            request.headers["Content-Length"].should eq(body.bytesize.to_s)
            request.headers["Host"].should eq("127.0.0.1:#{listener.local_address.port}")
            expected = "OTel-OTLP-Exporter-Crystal/#{SDK::VERSION}"
            expected = "#{product} #{expected}" if product
            request.headers["User-Agent"].should eq(expected)
            Collector.reply(socket)
          end
        end
      end
      [nil, "Distribution/3.1"].each do |product|
        exporter = Collector.defaults(listener, headers: reserved, user_agent_product: product)
        Collector.export(exporter).should eq(OTLPResult::Success)
        exporter.shutdown
      end
      Collector.finish(done)
    end
  end

  {% unless flag?(:without_zlib) %}
    it "sends gzipped OTLP JSON with the corresponding content headers" do
      Collector.collector do |listener|
        exporter = Collector.defaults(listener, protocol: OTLPExporter::Protocol::HttpJson, compression: OTLPExporter::Compression::Gzip)
        done = Collector.serve do
          Collector.accept(listener) do |socket|
            request, body = Collector.request(socket)
            request.headers["Content-Type"].should eq("application/json")
            request.headers["Content-Encoding"].should eq("gzip")
            decoded = Compress::Gzip::Reader.open(IO::Memory.new(body), &.gets_to_end)
            json = JSON.parse(decoded)
            json["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["name"].as_s.should eq("compressed")
            Collector.reply(socket, body: "{}")
          end
        end
        Collector.export(exporter, "compressed").should eq(OTLPResult::Success)
        Collector.finish(done)
        exporter.shutdown
      end
    end
  {% end %}

  it "accepts any 2xx and parses partial success only for a nonempty 200 response" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, protocol: OTLPExporter::Protocol::HttpJson)
      done = Collector.serve do
        [{200, ""}, {201, %({"partialSuccess":{"rejectedSpans":1}})}, {202, ""}, {204, nil}, {299, ""}].each do |status, body|
          Collector.accept(listener) do |socket|
            Collector.request(socket)
            Collector.reply(socket, status, body, headers: HTTP::Headers{"Connection" => "close"})
          end
        end
      end
      diagnostics = collect_diagnostics do
        5.times { Collector.export(exporter).should eq(OTLPResult::Success) }
      end
      Collector.finish(done)
      diagnostics.should be_empty
      exporter.shutdown
    end
  end

  it "reconnects immediately on a stale keep-alive socket but backs off after a response byte" do
    ["", "HTTP/1.1 503 Unavailable\r\nContent-Length: 5\r\n\r\nx"].each do |prefix|
      Collector.collector do |listener|
        exporter = Collector.defaults(listener)
        closed = Channel(Time::Instant).new(1)
        done = Collector.serve do
          started = Collector.accept(listener) do |socket|
            Collector.request(socket)
            Collector.reply(socket)
            Collector.request(socket)
            socket << prefix
            socket.flush
            Time.instant
          end
          closed.send(started)
          Collector.accept(listener) do |socket|
            Collector.request(socket)
            elapsed = Time.instant - Collector.event(closed)
            if prefix.empty?
              elapsed.should be < 450.milliseconds
            else
              elapsed.should be >= 450.milliseconds
            end
            Collector.reply(socket)
          end
        end
        Collector.export(exporter).should eq(OTLPResult::Success)
        Collector.export(exporter).should eq(OTLPResult::Success)
        Collector.finish(done)
        exporter.shutdown
      end
    end
  end

  it "uses the default timeout and warns once for a negative code-level timeout" do
    diagnostics = collect_diagnostics do
      exporter = OTLPExporter.new(timeout: -1.second, env: {"OTEL_EXPORTER_OTLP_TIMEOUT" => "123"})
      exporter.timeout.should eq(10.seconds)
    end
    diagnostics.map(&.[2]).should eq([Log::Severity::Warn])
    diagnostics.first[1].to_s.should contain("timeout")
  end

  it "succeeds on an empty batch without opening a connection" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener)
      listener.read_timeout = 150.milliseconds
      exporter.export([] of SDKTrace::SpanData, SDK::Deadline.after(150.milliseconds)).should eq(OTLPResult::Success)
      expect_raises(IO::TimeoutError) { listener.accept }
      exporter.shutdown
    end
  end

  it "reuses a connection after reading a chunked response through its trailers" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, protocol: OTLPExporter::Protocol::HttpJson, max_response_size: 2)
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          socket << "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\nX-Trailer: yes\r\n\r\n"
          socket.flush
          Collector.request(socket)
          Collector.reply(socket, body: "{}", headers: HTTP::Headers{"Connection" => "close"})
          Collector.expect_closed(socket)
        end
      end
      2.times { Collector.export(exporter).should eq(OTLPResult::Success) }
      Collector.finish(done)
      exporter.shutdown
    end
  end

  it "retries HTTP 429, 502, 503, and 504 without reporting recovered failures" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, timeout: 18.seconds)
      listener.read_timeout = 10.seconds
      done = Collector.serve do
        payload = nil
        replied = nil
        [429, 503, 502, 504, 200].each do |status|
          Collector.accept(listener) do |socket|
            _, body = Collector.request(socket)
            if previous = replied
              (Time.instant - previous).should be >= 450.milliseconds
            end
            payload ||= body
            body.should eq(payload)
            retry_after = {429 => "0", 503 => "-1"}.fetch(status, "999")
            headers = HTTP::Headers{"Retry-After" => retry_after}
            replied = Time.instant
            Collector.reply(socket, status, headers: headers)
          end
        end
      end
      diagnostics = collect_diagnostics do
        Collector.export(exporter, timeout: 18.seconds).should eq(OTLPResult::Success)
      end
      Collector.finish(done)
      diagnostics.should be_empty
      exporter.shutdown
    end
  end

  it "retries a connection that closes before sending a response" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener)
      done = Collector.serve do
        original = Collector.accept(listener) { |socket| Collector.request(socket)[1] }
        Collector.accept(listener) do |socket|
          Collector.request(socket)[1].should eq(original)
          Collector.reply(socket)
        end
      end
      Collector.export(exporter).should eq(OTLPResult::Success)
      Collector.finish(done)
      exporter.shutdown
    end
  end

  it "retries after a connection is refused" do
    Collector.collector do |listener|
      refused = TCPSocket.new
      refused.bind("127.0.0.1", 0)
      exporter = RefusedOTLPConnection.new(listener.local_address.port, refused.local_address.port)
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          Collector.reply(socket)
        end
      end
      Collector.export(exporter).should eq(OTLPResult::Success)
      Collector.finish(done)
      exporter.lookups.get.should eq(2)
      exporter.shutdown
    ensure
      refused.try &.close
    end
  end

  [400, 401, 500].each do |status|
    it "does not retry HTTP #{status} and reports one bounded RPC message" do
      Collector.collector do |listener|
        exporter = Collector.defaults(listener)
        done = Collector.serve do
          Collector.accept(listener) do |socket|
            Collector.request(socket)
            rpc = OpenTelemetry::Proto::Google::Rpc::Status.new(message: "é" * 512 + "extra")
            Collector.reply(socket, status, rpc.to_protobuf.to_s)
            Collector.expect_closed(socket)
          end
        end
        diagnostics = collect_diagnostics do
          Collector.export(exporter, timeout: 3.seconds).should eq(OTLPResult::Failure)
        end
        Collector.finish(done)
        diagnostics.map(&.[1]).should eq(["OTLP export failed with HTTP #{status}: #{"é" * 512}"])
        listener.read_timeout = 150.milliseconds
        expect_raises(IO::TimeoutError) { listener.accept }
        exporter.shutdown
      end
    end
  end
end

{% unless flag?(:win32) %}
  lib LibC
    fun usleep(useconds : UInt32) : Int
  end

  private class SlowOTLPResolver < OTLPExporter
    getter started = Channel(Nil).new(1)
    getter finished = Channel(Nil).new(1)
    getter lookups = Atomic(Int32).new(0)

    def initialize(port : Int32, @gate : IO::FileDescriptor)
      super(endpoint: "http://slow-otlp.test:#{port}/v1/traces", env: Collector::EMPTY_ENV)
    end

    protected def lookup_addresses(host : String, port : Int32) : Array(Socket::IPAddress)
      if @lookups.add(1) == 0
        @started.send(nil)
        {% if flag?(:execution_context) || (Fiber.class.has_method?(:syscall) && !flag?(:without_mt) && !flag?(:preview_mt)) %}
          {% if Fiber.class.has_method?(:syscall) %}
            Fiber.syscall { wait_for_release }
          {% else %}
            wait_for_release
          {% end %}
        {% else %}
          # The supervisor cannot release a gate while this scheduler is blocked.
          LibC.usleep(1_400_000_u32)
        {% end %}
        @finished.send(nil)
      end
      [Socket::IPAddress.new("127.0.0.1", port)]
    end

    private def wait_for_release : Nil
      byte = 0_u8
      LibC.read(@gate.fd, pointerof(byte), 1)
    end
  end
{% end %}

describe OTLPExporter do
  it "backs off after a past Retry-After date and caps large hints at the deadline" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener)
      done = Collector.serve do
        [HTTP.format_time(Time.utc - 1.hour), nil,
         HTTP.format_time(Time.utc + 1.hour), "99999999999999999999999999"].each do |header|
          Collector.accept(listener) do |socket|
            Collector.request(socket)
            if header
              Collector.reply(socket, 429, headers: HTTP::Headers{"Retry-After" => header})
            else
              Collector.reply(socket, headers: HTTP::Headers{"Connection" => "close"})
            end
          end
        end
      end
      before = Time.instant
      Collector.export(exporter).should eq(OTLPResult::Success)
      (Time.instant - before).should be >= 450.milliseconds
      diagnostics = collect_diagnostics do
        2.times do
          before = Time.instant
          Collector.export(exporter, timeout: 700.milliseconds).should eq(OTLPResult::Failure)
          (Time.instant - before).should be >= 650.milliseconds
        end
      end
      Collector.finish(done)
      diagnostics.map(&.[1]).should eq(["OTLP export failed with HTTP 429"] * 2)
      exporter.shutdown
    end
  end

  it "shares one deadline across the Retry-After wait and a second attempt's response phases" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, timeout: 1800.milliseconds)
      done = Collector.serve do
        replied = Collector.accept(listener) do |socket|
          Collector.request(socket)
          start = Time.instant
          Collector.reply(socket, 503, headers: HTTP::Headers{"Retry-After" => "1"})
          start
        end
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          (Time.instant - replied).should be >= 900.milliseconds
          socket << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nx"
          socket.flush
          socket.read_timeout = 1300.milliseconds
          Collector.expect_closed(socket)
        end
      end
      diagnostics = collect_diagnostics do
        Collector.export(exporter, timeout: nil).should eq(OTLPResult::Failure)
      end
      Collector.finish(done)
      diagnostics.map(&.[1]).should eq(["OTLP export failed with HTTP 503"])
      exporter.shutdown
    end
  end

  it "aborts trickled response headers at the exporter deadline" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, timeout: 1.second)
      started = Channel(Nil).new(1)
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          socket << "HTTP/1.1 200 OK\r\nX-Trickle: "
          socket.flush
          Collector.trickle(socket, started)
        end
      end
      before = Time.instant
      collect_diagnostics { Collector.export(exporter, timeout: nil).should eq(OTLPResult::Failure) }
      (Time.instant - before).should be < 4.seconds
      Collector.event(started)
      Collector.finish(done)
      exporter.shutdown
    end
  end

  it "uses a finite caller deadline with unlimited exporter timeout and discards the trickled body socket" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, timeout: Time::Span.zero)
      started = Channel(Nil).new(1)
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          socket << "HTTP/1.1 200 OK\r\nContent-Length: 200\r\n\r\n"
          socket.flush
          Collector.trickle(socket, started)
        end
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          Collector.reply(socket)
        end
      end
      before = Time.instant
      collect_diagnostics do
        Collector.export(exporter, timeout: 1.second).should eq(OTLPResult::Failure)
      end
      (Time.instant - before).should be < 4.seconds
      Collector.event(started)
      Collector.export(exporter).should eq(OTLPResult::Success)
      Collector.finish(done)
      exporter.shutdown
    end
  end

  {% unless flag?(:without_openssl) %}
    [:handshake, :response].each do |phase|
      it "aborts TLS during #{phase} and exports again on a fresh connection" do
        Collector.with_tls do |tls, cert, key|
          Collector.collector do |listener|
            env = {
              "OTEL_EXPORTER_OTLP_CERTIFICATE"               => "unused.pem",
              "OTEL_EXPORTER_OTLP_TRACES_CERTIFICATE"        => cert,
              "OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE"        => cert,
              "OTEL_EXPORTER_OTLP_TRACES_CLIENT_CERTIFICATE" => "overridden.pem",
              "OTEL_EXPORTER_OTLP_CLIENT_KEY"                => "unused.pem",
              "OTEL_EXPORTER_OTLP_TRACES_CLIENT_KEY"         => key,
              "OTEL_EXPORTER_OTLP_INSECURE"                  => "true",
            }
            exporter = OTLPExporter.new(endpoint: Collector.endpoint(listener, "https"), client_certificate: cert, env: env)
            reached = Channel(Nil).new(1)
            done = Collector.serve do
              Collector.accept(listener) do |raw|
                if phase == :handshake
                  raw.read_byte.should eq(22_u8) # TLS handshake record
                  reached.send(nil)
                  raw.gets_to_end.should_not be_empty # the rest of ClientHello, then EOF
                else
                  peer = OpenSSL::SSL::Socket::Server.new(raw, context: tls)
                  Collector.request(peer)
                  Collector.reply(peer)
                  Collector.request(peer)
                  peer << "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\nx"
                  peer.flush
                  reached.send(nil)
                  Collector.expect_closed(raw)
                end
              end
              Collector.accept(listener) do |raw|
                peer = OpenSSL::SSL::Socket::Server.new(raw, context: tls)
                Collector.request(peer)
                Collector.reply(peer)
              end
            end

            if phase == :response
              Collector.export(exporter, timeout: Collector::GUARDED).should eq(OTLPResult::Success)
            end
            before = Time.instant
            collect_diagnostics { Collector.export(exporter, timeout: 2.seconds).should eq(OTLPResult::Failure) }
            (Time.instant - before).should be < 5.seconds
            Collector.event(reached)
            Collector.export(exporter).should eq(OTLPResult::Success)
            Collector.finish(done)
            exporter.shutdown
          end
        end
      end
    end
  {% end %}

  {% unless flag?(:win32) %}
    it "fences late DNS results and follows the runtime's resolver deadline behavior" do
      IO.pipe(read_blocking: true) do |reader, writer|
        Collector.collector do |listener|
          exporter = SlowOTLPResolver.new(listener.local_address.port, reader)
          done = Collector.serve do
            Collector.accept(listener) do |socket|
              request = OTLPRequest.from_protobuf(IO::Memory.new(Collector.request(socket)[1]))
              Collector.span_name(request).should eq("fresh")
              Collector.reply(socket)
            end
          end

          result = Channel(OTLPResult).new(1)
          start = Time.instant
          diagnostics = collect_diagnostics do
            spawn { result.send(Collector.export(exporter, "late", timeout: 450.milliseconds)) }
            Collector.event(exporter.started)
            Collector.event(result).should eq(OTLPResult::Failure)

            {% if flag?(:execution_context) || (Fiber.class.has_method?(:syscall) && !flag?(:without_mt) && !flag?(:preview_mt)) %}
              (Time.instant - start).should be < 3.seconds
              select
              when exporter.finished.receive
                fail "Lookup finished before the deadline"
              else
              end
              {% unless Fiber.class.has_method?(:syscall) %}
                Collector.export(exporter, "busy", timeout: 250.milliseconds).should eq(OTLPResult::Failure)
                exporter.lookups.get.should eq(1)
              {% end %}
              writer.write_byte(1_u8)
            {% else %}
              (Time.instant - start).should be >= 1.second
            {% end %}
            Collector.event(exporter.finished)
            Collector.export(exporter, "fresh").should eq(OTLPResult::Success)
          end
          diagnostics.size.should be >= 1
          exporter.lookups.get.should eq(2)
          Collector.finish(done)
          exporter.shutdown
        end
      end
    end
  {% end %}

  it "aborts an in-flight attempt on shutdown and rejects subsequent exports" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, timeout: Time::Span.zero)
      result = Channel(OTLPResult).new(1)
      received = Channel(Nil).new(1)
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          received.send(nil)
          Collector.expect_closed(socket)
        end
      end
      spawn { result.send(Collector.export(exporter, timeout: nil)) }
      Collector.event(received)
      exporter.shutdown.should eq(SDK::Result::Success)
      Collector.event(result).should eq(OTLPResult::Failure)
      Collector.finish(done)
      Collector.export(exporter).should eq(OTLPResult::Failure)
      exporter.shutdown.should eq(SDK::Result::Success)
    end
  end

  it "drops an oversized encoded request before connecting or compressing it" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, max_request_size: 1, compression: OTLPExporter::Compression::Gzip)
      diagnostics = collect_diagnostics do
        Collector.export(exporter).should eq(OTLPResult::Failure)
      end
      diagnostics.map(&.[1]).should eq(["OTLP request exceeds 1 bytes"])
      listener.read_timeout = 150.milliseconds
      expect_raises(IO::TimeoutError) { listener.accept }
      exporter.shutdown
    end
  end

  it "rejects an oversized chunked response without retry and uses a fresh connection next time" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, max_response_size: 8)
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          socket << "HTTP/1.1 503 Service Unavailable\r\nTransfer-Encoding: chunked\r\nRetry-After: 0\r\n\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n"
          socket.flush
          Collector.expect_closed(socket)
        end
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          Collector.reply(socket)
        end
      end
      diagnostics = collect_diagnostics do
        Collector.export(exporter).should eq(OTLPResult::Failure)
      end
      diagnostics.map(&.[1]).should eq(["OTLP HTTP 503 response exceeds 8 bytes"])
      Collector.export(exporter).should eq(OTLPResult::Success)
      Collector.finish(done)
      exporter.shutdown
    end
  end

  it "reports malformed 200 bodies as accepted, including an invalid protobuf length" do
    Collector.collector do |listener|
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          Collector.reply(socket, body: String.new(Bytes[0x0a, 0xff, 0xff, 0xff, 0xff, 0x07]))
        end
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          Collector.reply(socket, body: "{")
        end
      end
      diagnostics = collect_diagnostics do
        [OTLPExporter::Protocol::HttpProtobuf, OTLPExporter::Protocol::HttpJson].each do |protocol|
          exporter = Collector.defaults(listener, protocol: protocol)
          Collector.export(exporter).should eq(OTLPResult::Success)
          exporter.shutdown
        end
      end
      Collector.finish(done)
      diagnostics.map(&.[1]).should eq(["Could not decode OTLP HTTP 200 response"] * 2)
      diagnostics.map(&.[2]).should eq([Log::Severity::Warn] * 2)
    end
  end

  it "classifies unexpected response encodings by status and closes their connections" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, protocol: OTLPExporter::Protocol::HttpJson)
      done = Collector.serve do
        [200, 400, 503, 200].each_with_index do |status, index|
          Collector.accept(listener) do |socket|
            Collector.request(socket)
            if index < 3
              socket << "HTTP/1.1 #{status} Test\r\nContent-Encoding: gzip\r\nRetry-After: 0\r\nContent-Length: 12\r\n\r\n"
              socket.flush
              Collector.expect_closed(socket)
            else
              Collector.reply(socket, body: "{}")
            end
          end
        end
      end
      diagnostics = collect_diagnostics do
        Collector.export(exporter).should eq(OTLPResult::Success)
        Collector.export(exporter).should eq(OTLPResult::Failure)
        Collector.export(exporter).should eq(OTLPResult::Success)
      end
      Collector.finish(done)
      diagnostics.map(&.[1]).should eq(["OTLP export failed with HTTP 400"])
      exporter.shutdown
    end
  end

  it "accepts empty and zero-valued partial-success messages without warnings" do
    Collector.collector do |listener|
      messages = {OTLPExporter::Protocol::HttpProtobuf => [String.new(Bytes[0x0a, 0x00])],
                  OTLPExporter::Protocol::HttpJson     => [%({"partialSuccess":{}}), %({"partialSuccess":{"rejectedSpans":"0","errorMessage":""}})]}
      done = Collector.serve do
        messages.each_value do |bodies|
          bodies.each do |body|
            Collector.accept(listener) do |socket|
              Collector.request(socket)
              Collector.reply(socket, body: body)
            end
          end
        end
      end
      diagnostics = collect_diagnostics do
        messages.each do |protocol, bodies|
          bodies.each do
            exporter = Collector.defaults(listener, protocol: protocol)
            Collector.export(exporter).should eq(OTLPResult::Success)
            exporter.shutdown
          end
        end
      end
      Collector.finish(done)
      diagnostics.should be_empty
    end
  end

  it "reports protobuf and JSON partial success once without retrying either" do
    Collector.collector do |listener|
      proto = OTLPResponse.new(partial_success: OTLPPartial.new(rejected_spans: 2_i64, error_message: "protobuf warning"))
      json = %({"partialSuccess":{"rejectedSpans":"0","errorMessage":"JSON warning"}})
      done = Collector.serve do
        [proto.to_protobuf.to_s, json].each do |body|
          Collector.accept(listener) do |socket|
            Collector.request(socket)
            Collector.reply(socket, body: body)
            Collector.expect_closed(socket)
          end
        end
      end
      diagnostics = collect_diagnostics do
        [OTLPExporter::Protocol::HttpProtobuf, OTLPExporter::Protocol::HttpJson].each do |protocol|
          exporter = Collector.defaults(listener, protocol: protocol)
          Collector.export(exporter).should eq(OTLPResult::Success)
          exporter.shutdown
        end
      end
      Collector.finish(done)
      diagnostics.map(&.[1]).should eq([
        "OTLP partial success (2 rejected spans): protobuf warning",
        "OTLP partial success (0 rejected spans): JSON warning",
      ])
      diagnostics.map(&.[2]).should eq([Log::Severity::Warn] * 2)
    end
  end

  it "allows the error handler to reenter shutdown and ignores exceptions from the handler" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, protocol: OTLPExporter::Protocol::HttpJson)
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          Collector.request(socket)
          Collector.reply(socket, 400, %({"message":"JSON error"}))
        end
      end
      previous = OpenTelemetry.error_handler
      stopped = nil
      message = nil
      begin
        OpenTelemetry.error_handler = OpenTelemetry::ProcErrorHandler.new do |_, diagnostic, _|
          message = diagnostic
          stopped = exporter.shutdown
          raise "handler raised"
        end
        Collector.export(exporter).should eq(OTLPResult::Failure)
      ensure
        OpenTelemetry.error_handler = previous
      end
      stopped.should eq(SDK::Result::Success)
      message.should eq("OTLP export failed with HTTP 400: JSON error")
      Collector.export(exporter).should eq(OTLPResult::Failure)
      Collector.finish(done)
    end
  end

  it "runs the HTTP instrumentation hook in a suppressed context and restores the caller's context" do
    Collector.collector do |listener|
      exporter = Collector.defaults(listener, headers: {"X-OTLP-Spec-Hook" => "observe"})
      done = Collector.serve do
        Collector.accept(listener) do |socket|
          headers = Collector.request(socket)[0].headers
          headers.has_key?("traceparent").should be_false
          Collector.reply(socket)
        end
      end
      key = Context::Key(String).new("otel-wp5")
      context = Context.root.with_value(key, "caller")
      Context.with(context) do
        Collector.export(exporter).should eq(OTLPResult::Success)
        Context.current[key]?.should eq("caller")
        Context.current.instrumentation_suppressed?.should be_false
      end
      Collector.event(Collector::HOOK).should be_true
      Collector.finish(done)
      exporter.shutdown
    end
  end
end
