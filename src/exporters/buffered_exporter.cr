require "nbchannel"

module OpenTelemetry
  class Exporter
    # A BufferedExporter provides a channel that can receive data to export,
    # defines a `start` method that will spawn a fiber to consume data that
    # enters the channel, and a `handle` method that will handle each data
    # element as it is received.
    module BufferedExporter
      include UnbufferedExporter

      @buffer : NBChannel(Elements) = NBChannel(Elements).new
      property batch_threshold = 100
      property batch_latency = 5
      property batch_interval = 0.05

      private def batch_instant
        Time.instant
      end

      def loop_and_receive
        elements = [] of Elements
        elements_size = 0
        mark = batch_instant
        oldsize = 0
        last_inspect = mark
        loop do
          # Consume elements into an internal buffer until the buffer is greater than
          # the threshold size for a processing batch, or there is nothing left to
          # consume.
          while elements_size < @batch_threshold && (element = @buffer.receive?)
            elements << element
            elements_size += element.size
          end

          if oldsize != elements.size || (batch_instant - last_inspect).total_seconds > 1
            oldsize = elements.size
            last_inspect = batch_instant
            {% if flag? :DEBUG %}
              puts "#{self.object_id} : #{elements.size} >= #{@batch_threshold} || #{(batch_instant - mark).total_seconds} >= #{@batch_latency}"
            {% end %}
          end
          # If the internal buffer has reached the processing threshold size, or
          # if it has been longer than the batch_latency in seconds, then handle
          # each of the elements.
          if elements.size >= @batch_threshold || (batch_instant - mark).total_seconds >= @batch_latency
            handle(elements)
            elements.clear
            elements_size = 0
            mark = batch_instant
          end

          break if reaped?
          sleep(Time::Span.new(nanoseconds: 1))
        end

        # Stopping: hand off whatever is still buffered, in batches.
        loop do
          while elements_size < @batch_threshold && (element = @buffer.receive?)
            elements << element
            elements_size += element.size
          end
          break if elements.empty?

          handle(elements)
          elements.clear
          elements_size = 0
        end
      end
    end
  end
end
