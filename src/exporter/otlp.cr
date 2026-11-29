require "http/client"
require "sync/mutex"
{% unless flag?(:without_openssl) %}
  require "openssl"
{% end %}
{% unless flag?(:without_zlib) %}
  require "compress/gzip"
{% end %}

module OpenTelemetry::Exporter
  class OTLP < SDK::Trace::SpanExporter
  end
end

# Load the codec files after declaring the concrete exporter.
require "./otlp/encoding"
require "./otlp/proto_encoder"
require "./otlp/json_encoder"
require "./otlp/json_decoder"

module OpenTelemetry::Exporter
  # Exports spans using OTLP over HTTP/1.1 with protobuf or JSON.
  #
  # A hostname lookup can overrun the export timeout on Crystal runtimes without
  # execution contexts. IP literals and reused connections bypass name lookup.
  # Concurrency: the processor serializes exports. Flush and shutdown are safe during export.
  class OTLP
    private alias ExportResult = SDK::Trace::ExportResult

    private SUPPRESSED_CONTEXT = Context.root.suppress_instrumentation

    @options : Options
    @resolver = Resolver.new
    @transport : Transport
    @lock = Sync::Mutex.new
    @stopped = Channel(Nil).new
    @closed = Atomic(Bool).new(false)
    @active : Attempt?
    @idle : Connection?

    def initialize(*, endpoint : (String | URI)? = nil, headers : Hash(String, String)? = nil,
                   protocol : Protocol? = nil, compression : Compression? = nil, timeout : Time::Span? = nil,
                   certificate : String? = nil, client_key : String? = nil, client_certificate : String? = nil,
                   max_request_size : Int32 = 64 * 1024 * 1024, max_response_size : Int32 = 4 * 1024 * 1024,
                   user_agent_product : String? = nil, env = ENV)
      @options = Options.new(endpoint, headers, protocol, compression, timeout, certificate, client_key, client_certificate,
        max_request_size, max_response_size, user_agent_product, env)
      @transport = Transport.new(@options)
    end

    # Returns a copy of the endpoint, including the resolved trace path.
    def endpoint : URI
      @options.endpoint.dup
    end

    delegate protocol, compression, timeout, to: @options

    def export(spans : Array(SDK::Trace::SpanData), deadline : SDK::Deadline) : ExportResult
      return ExportResult::Success if spans.empty?

      deadline = deadline.min(SDK::Deadline.from_config(timeout))
      Context.with(SUPPRESSED_CONTEXT) do
        export_batch(spans, deadline)
      rescue ex
        fail_export("Could not export OTLP spans", ex)
      end
    rescue ex
      fail_export("Could not start OTLP export", ex)
    end

    def shutdown? : Bool
      @closed.get
    end

    # Stops retries, aborts an active attempt, and closes any idle connection.
    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      active, idle = @lock.synchronize do
        return SDK::Result::Success if @closed.swap(true)

        connection = @idle
        @idle = nil
        {@active, connection}
      end

      @stopped.close
      if active
        active.abandon
        active.close_raw
      end
      Attempt.close_raw(idle.try(&.raw))
      SDK::Result::Success
    rescue
      SDK::Result::Failure
    end

    # Resolves a hostname before opening a connection. IP literals bypass this method.
    protected def lookup_addresses(host : String, port : Int32) : Array(Socket::IPAddress)
      Socket::Addrinfo.tcp(host, port).map(&.ip_address)
    end

    private def export_batch(spans, deadline) : ExportResult
      return ExportResult::Failure if @closed.get
      return fail_export("OTLP export deadline exceeded") if deadline.expired?
      if error = @options.error
        return fail_export(error)
      end

      encoded = protocol.http_json? ? JsonEncoder.encode(spans).try(&.to_slice) : ProtoEncoder.encode(spans)
      return ExportResult::Failure unless encoded
      return fail_export("OTLP request exceeds #{@options.max_request_size} bytes") if encoded.size > @options.max_request_size
      return fail_export("OTLP export deadline exceeded") if deadline.expired?
      return ExportResult::Failure if @closed.get

      payload = compression.gzip? ? gzip(encoded) : encoded
      export_payload(payload, deadline)
    end

    private def gzip(body : Bytes) : Bytes
      {% if flag?(:without_zlib) %}
        raise ArgumentError.new("OTLP gzip compression requires zlib")
      {% else %}
        compressed = IO::Memory.new
        Compress::Gzip::Writer.open(compressed) { |writer| writer.write(body) }
        compressed.to_slice
      {% end %}
    end

    private def export_payload(payload, deadline) : ExportResult
      last_failure = nil
      ceiling = 1.second
      while exporting?(deadline)
        break unless outcome = run_attempt(payload, deadline)
        break unless exporting?(deadline)

        if outcome.success?
          if warning = outcome.message
            OpenTelemetry.handle_error(message: warning, severity: :warn)
          end
          return ExportResult::Success
        end

        last_failure = outcome
        break unless outcome.retryable?
        # The reused socket has been discarded. A failure on the fresh socket
        # uses the regular backoff.
        next if outcome.stale_connection?
        break unless wait_to_retry(outcome.retry_after, ceiling, deadline)

        ceiling = Math.min(ceiling * 2, 30.seconds)
      end

      if failure = last_failure
        fail_export(failure.message || "Could not export OTLP spans", failure.exception)
      elsif @closed.get
        ExportResult::Failure
      else
        fail_export("OTLP export deadline exceeded")
      end
    end

    private def wait_to_retry(retry_after : Time::Span?, ceiling : Time::Span, deadline : SDK::Deadline) : Bool
      return false unless exporting?(deadline)

      remaining = deadline.remaining
      delay = Retry.backoff(ceiling)
      delay = Math.max(delay, retry_after) if retry_after
      capped = remaining && delay >= remaining
      delay = Math.min(delay, remaining) if remaining
      while delay.positive?
        # Very large Retry-After deltas may exceed the runtime timer's range.
        interval = Math.min(delay, 1.day)
        wait_until = SDK::Deadline.after(interval).min(deadline)
        select
        when @stopped.receive?
          return false
        when timeout(wait_until.remaining || interval)
        end
        return false unless exporting?(deadline)

        delay -= interval
      end
      !capped && exporting?(deadline)
    end

    private def exporting?(deadline : SDK::Deadline) : Bool
      !@closed.get && !deadline.expired?
    end

    private def run_attempt(payload : Bytes, deadline : SDK::Deadline) : Outcome?
      attempt = @lock.synchronize do
        return if @closed.get || @active

        active = Attempt.new(deadline, @idle)
        @idle = nil
        @active = active
      end

      begin
        spawn do
          attempt.run { perform_attempt(attempt, payload) }
        end
        result = attempt.wait
      ensure
        attempt.abandon
        reusable = result.try(&.[1])
        @lock.synchronize do
          @active = nil
          if reusable && exporting?(deadline)
            attempt.release_raw
            @idle = reusable
          end
        end
        attempt.close_raw
      end
      result.try(&.[0])
    end

    private def perform_attempt(attempt : Attempt, payload : Bytes) : {Outcome, Connection?}
      Context.with(SUPPRESSED_CONTEXT) do
        attempt.remaining!
        connection = attempt.idle || open_connection(attempt)
        @transport.send(connection, payload, attempt)
      end
    rescue ex
      stale = !attempt.idle.nil? && !attempt.response_started?
      {Outcome.new(retryable: Retry.retryable?(ex), message: "OTLP HTTP attempt failed", exception: ex, stale_connection: stale), nil}
    end

    private def open_connection(attempt : Attempt) : Connection
      host = @options.hostname
      addresses = @resolver.resolve(host, @options.port) { lookup_addresses(host, @options.port) }
      attempt.remaining!
      raw = connect(addresses, attempt)
      Connection.new(raw, @options, attempt)
    end

    private def connect(addresses : Array(Socket::IPAddress), attempt : Attempt) : TCPSocket
      last_error = nil
      addresses.each do |address|
        attempt.remaining!
        raw = TCPSocket.new(address.family)
        attempt.publish(raw)
        begin
          raw.connect(address, timeout: attempt.remaining!)
          return raw
        rescue ex : IO::Error
          last_error = ex
          attempt.close_raw
        end
      end
      raise(last_error || IO::Error.new("No OTLP collector addresses found"))
    end

    private def fail_export(message : String, exception : Exception? = nil) : ExportResult
      OpenTelemetry.handle_error(exception, message)
      ExportResult::Failure
    end
  end
end

require "./otlp/options"
require "./otlp/headers"
require "./otlp/attempt"
require "./otlp/resolver"
require "./otlp/connection"
require "./otlp/retry"
require "./otlp/transport"
