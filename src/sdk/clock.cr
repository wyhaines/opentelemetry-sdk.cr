module OpenTelemetry::SDK
  # Supplies wall-clock timestamps for telemetry.
  # Concurrency: implementations must be safe to call from any fiber and thread.
  abstract class Clock
    abstract def now : Time
  end

  private class SystemClock < Clock
    def now : Time
      Time.utc
    end
  end

  private CLOCK = Atomic(Clock).new(SystemClock.new)

  def self.clock : Clock
    CLOCK.get
  end

  # Installs a process-wide wall clock. Deadlines continue to use the monotonic clock.
  def self.clock=(clock : Clock) : Clock
    CLOCK.set(clock)
    clock
  end

  # :nodoc:
  protected def self.span_timestamp : Time
    clock.now
  rescue ex
    OpenTelemetry.handle_error(ex, "Could not read SDK clock")
    Time.utc
  end
end
