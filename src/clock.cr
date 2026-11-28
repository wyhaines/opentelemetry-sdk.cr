module OpenTelemetry
  abstract class Clock
    abstract def instant : Time::Instant
    abstract def utc : Time
  end

  class TimeClock < Clock
    @[AlwaysInline]
    def instant : Time::Instant
      Time.instant
    end

    @[AlwaysInline]
    def utc : Time
      Time.utc
    end
  end
end
