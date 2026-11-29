module OpenTelemetry::SDK::Trace
  # Synchronously observes recording spans. Start and end callbacks should return promptly.
  # Concurrency: implementations must support concurrent calls to all methods.
  abstract class SpanProcessor
    abstract def on_start(span : ReadWriteSpan, parent_context : Context) : Nil
    abstract def on_end(span : SpanData) : Nil
    abstract def force_flush(timeout : Time::Span? = 30.seconds) : SDK::Result

    # Flushes pending work and releases resources. Subsequent span callbacks are ignored.
    abstract def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
  end
end
