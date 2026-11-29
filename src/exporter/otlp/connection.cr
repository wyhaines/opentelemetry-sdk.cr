class OpenTelemetry::Exporter::OTLP
  private class Connection
    # Use the stdlib serializer, streaming parser and instrumentation hook. The
    # standard exec path can close the wrapped IO and perform an internal retry.
    private class Client < HTTP::Client
      def initialize(@transport : IO, host : String, port : Int32)
        super(@transport, host, port)
      end

      def post_once(request : HTTP::Request, raw : TCPSocket, attempt : Attempt, &)
        around_exec(request) do
          raw.write_timeout = attempt.remaining!
          request.to_io(@transport)
          @transport.flush
          if attempt.idle
            raw.read_timeout = attempt.remaining!
            # Both the raw socket and the TLS stream buffer the peeked bytes.
            # Once a byte arrives, leave retries to the normal response policy.
            attempt.response_started = @transport.peek.try(&.empty?) == false
          end

          loop do
            raw.read_timeout = attempt.remaining!
            result = HTTP::Client::Response.from_io?(@transport, decompress: false) do |response|
              raise IO::EOFError.new("Collector disconnected before an OTLP response") unless response
              next :interim if response.status.informational? && response.status_code != 101

              yield response
            end
            next if result.is_a?(Symbol)

            break result || raise ArgumentError.new("Invalid or incomplete OTLP response headers")
          end
        end
      end
    end

    getter raw : TCPSocket
    @client : Client

    def initialize(@raw : TCPSocket, options : Options, attempt : Attempt)
      io = tls_io(options, attempt) if options.tls?
      @client = Client.new(io || @raw, options.hostname, options.port)
    end

    def post(request : HTTP::Request, attempt : Attempt, &)
      @client.post_once(request, @raw, attempt) { |response| yield response }
    end

    private def tls_io(options, attempt) : IO
      {% if flag?(:without_openssl) %}
        raise ArgumentError.new("HTTPS OTLP endpoints require OpenSSL")
      {% else %}
        attempt.remaining!
        context = OpenSSL::SSL::Context::Client.new
        options.certificate.try { |path| context.ca_certificates = path }
        options.client_certificate.try { |path| context.certificate_chain = path }
        options.client_key.try { |path| context.private_key = path }
        @raw.read_timeout = @raw.write_timeout = attempt.remaining!
        OpenSSL::SSL::Socket::Client.new(@raw, context: context, hostname: options.hostname)
      {% end %}
    end
  end
end
