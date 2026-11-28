require "csuuid"
require "random/secure"

module OpenTelemetry::SDK::Trace
  # Generates valid, nonzero identifiers for new traces and spans.
  # Concurrency: implementations must be safe for concurrent use.
  abstract class IdGenerator
    abstract def trace_id : OpenTelemetry::Trace::TraceId
    abstract def span_id : OpenTelemetry::Trace::SpanId

    # Opt-in IDs carrying a CSUUID wall-clock timestamp for traces and a counter for spans.
    # Concurrency: trace generation is serialized and the span counter is process-wide and atomic.
    class Chronological < IdGenerator
      @@span_counter = Atomic(UInt64).new(Random::Secure.rand(UInt64::MIN..UInt64::MAX))

      # Compare using CSUUID's timestamp order. A wall-clock rollback can make a later ID sort earlier.
      #
      # Consecutive calls in one nanosecond can issue 2^48 distinct IDs. Revisiting a timestamp
      # draws a fresh suffix, with a collision probability of about k / 2^48 against k previous
      # IDs in that nanosecond. Across processes, bounds assume independent csuuid random state.
      def trace_id : OpenTelemetry::Trace::TraceId
        loop do
          id = OpenTelemetry::Trace::TraceId.from_bytes(unique_trace_id_bytes)
          return id if id && id.valid?
        end
      rescue ex
        OpenTelemetry.handle_error(ex, "Could not generate a chronological trace ID")
        OpenTelemetry::Trace::TraceId::INVALID
      end

      # csuuid serializes `CSUUID.unique` with its own lock in multi-threaded builds. A
      # single-threaded build has only one thread running Crystal code.
      private def unique_trace_id_bytes : Bytes
        CSUUID.unique.bytes
      end

      # Each uninterrupted seed epoch yields 2^64 - 1 distinct nonzero IDs. Independently
      # seeded processes issuing N and M IDs overlap with probability about (N + M) / 2^64.
      def span_id : OpenTelemetry::Trace::SpanId
        loop do
          value = @@span_counter.add(1_u64)
          return OpenTelemetry::Trace::SpanId.new(value) unless value.zero?
        end
      rescue ex
        OpenTelemetry.handle_error(ex, "Could not generate a chronological span ID")
        OpenTelemetry::Trace::SpanId::INVALID
      end

      # Starts a new span-counter epoch. Call in a quiescent forked child before it starts spans.
      # The new sequence can overlap the old one. A fork copies csuuid's state, and this method
      # leaves that state alone. Trace IDs in a forked child require separately seeded csuuid RNG state.
      def self.reseed : Nil
        @@span_counter.set(Random::Secure.rand(UInt64::MIN..UInt64::MAX))
      rescue ex
        OpenTelemetry.handle_error(ex, "Could not reseed the chronological span ID counter")
      end
    end
  end

  # The default ID generator, using Crystal's thread-local random source.
  # Concurrency: safe for concurrent use across fibers and threads.
  class RandomIdGenerator < IdGenerator
    def trace_id : OpenTelemetry::Trace::TraceId
      loop do
        id = OpenTelemetry::Trace::TraceId.new(Random.rand(UInt64::MIN..UInt64::MAX), Random.rand(UInt64::MIN..UInt64::MAX))
        return id if id.valid?
      end
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not generate a random trace ID")
      OpenTelemetry::Trace::TraceId::INVALID
    end

    def span_id : OpenTelemetry::Trace::SpanId
      loop do
        value = Random.rand(UInt64::MIN..UInt64::MAX)
        return OpenTelemetry::Trace::SpanId.new(value) unless value.zero?
      end
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not generate a random span ID")
      OpenTelemetry::Trace::SpanId::INVALID
    end
  end
end
