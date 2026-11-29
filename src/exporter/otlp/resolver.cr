class OpenTelemetry::Exporter::OTLP
  private class Resolver
    {% if flag?(:execution_context) && !Fiber.class.has_method?(:syscall) %}
      @busy = Atomic(Bool).new(false)
    {% end %}

    def resolve(host : String, port : Int32, &lookup : -> Array(Socket::IPAddress)) : Array(Socket::IPAddress)
      if Socket::IPAddress.valid?(host)
        return [Socket::IPAddress.new(host, port)]
      end

      lookup_host(lookup)
    end

    {% if flag?(:execution_context) && !Fiber.class.has_method?(:syscall) %}
      private def lookup_host(lookup : -> Array(Socket::IPAddress)) : Array(Socket::IPAddress)
        _, acquired = @busy.compare_and_set(false, true)
        raise IO::Error.new("An OTLP DNS lookup is still running") unless acquired

        result = Channel(Array(Socket::IPAddress) | Exception).new(1)
        begin
          Fiber::ExecutionContext::Isolated.new("otel-otlp-dns") do
            addresses = begin
              Context.with(SUPPRESSED_CONTEXT) { lookup.call }
            rescue ex
              ex
            ensure
              @busy.set(false)
            end
            result.send(addresses)
          end
        rescue ex
          @busy.set(false)
          raise ex
        end

        case addresses = result.receive
        in Exception
          raise addresses
        in Array(Socket::IPAddress)
          addresses
        end
      end
    {% else %}
      private def lookup_host(lookup : -> Array(Socket::IPAddress)) : Array(Socket::IPAddress)
        # Current Crystal calls Fiber.syscall inside getaddrinfo. With the
        # single-threaded scheduler, the call still blocks until DNS returns.
        lookup.call
      end
    {% end %}
  end
end
