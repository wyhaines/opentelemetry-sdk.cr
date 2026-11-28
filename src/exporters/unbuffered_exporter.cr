module OpenTelemetry
  class Exporter
    # This module provides the base implementation for building exporters. It
    # provides a Channel into which data elements to be exported are sent. It
    # also defines a `start` method that will create a fiber which will listen
    # on this channel for data waiting to be exported. That fiber will consume
    # the element, and pass it to a `handle` method for actual dispatch.
    # It is expected that subclasses will override at least the `handle` method
    # with their own functionality.
    module UnbufferedExporter
      @buffer : Channel(Elements) = Channel(Elements).new
      @reap_semaphore : NBChannel(Bool) = NBChannel(Bool).new
      @reaped : Bool = false
      @lifecycle : Mutex = Mutex.new
      @started : Bool = false
      @shutdown : Bool = false
      @failed : Bool = false
      @stopped : Channel(Nil) = Channel(Nil).new

      def do_reap
        @reap_semaphore.send(true)
      end

      def initialize(*_junk, **_kwjunk)
        start
      end

      def initialize(&)
        yield self
        start
      end

      def export(elements : Array(Elements))
        elements.each do |element|
          export element
        end
      end

      # Elements exported after `#shutdown`, or after the export fiber died,
      # are dropped.
      def export(element : Elements)
        return if @shutdown

        @buffer.send element
      rescue Channel::ClosedError
      end

      # Spawns the export fiber. Does nothing if it was already started, or if
      # the exporter was shut down.
      def start
        @lifecycle.synchronize do
          return if @started || @shutdown
          @started = true
        end

        spawn do
          loop_and_receive
        rescue ex
          @failed = true
          OpenTelemetry.handle_error(ex)
        ensure
          # Wake any senders still waiting on a fiber that is gone.
          @buffer.close
          @stopped.close
        end
      end

      # Stops the export fiber once it has handled everything already exported
      # to it. Elements exported afterward are dropped. Returns `false` if the
      # fiber is still running after *timeout*, or if it died with an error;
      # calling it again waits again.
      def shutdown(timeout : Time::Span = 30.seconds) : Bool
        started = @lifecycle.synchronize do
          unless @shutdown
            @shutdown = true
            # Close before reaping, so the fiber's last drain sees every
            # element that was accepted.
            @buffer.close
            do_reap
          end
          @started
        end
        return true unless started

        select
        when @stopped.receive?
          !@failed
        when timeout(timeout)
          false
        end
      end

      def reaped?
        if @reaped || @reap_semaphore.receive?
          @reaped = true
        end

        @reaped
      end

      def loop_and_receive
        loop do
          while element = @buffer.receive?
            handle element
          end

          break if reaped? || @buffer.closed?
          sleep(Time::Span.new(nanoseconds: 1))
        end
      end

      @[AlwaysInline]
      def inject_telemetry_attributes(element)
        element["telemetry.sdk.name"] = "opentelemetry"
        element["telemetry.sdk.language"] = "crystal"
        element["telemetry.sdk.version"] = OpenTelemetry::SDK::VERSION
      end

      @[AlwaysInline]
      def handle(element)
        inject_telemetry_attributes element
        handle [element]
      end

      abstract def handle(elements : Array(Elements))
    end
  end
end
