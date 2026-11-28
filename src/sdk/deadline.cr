module OpenTelemetry::SDK
  # An absolute monotonic deadline or an unlimited budget.
  # Concurrency: immutable and safe to share.
  struct Deadline
    private def initialize(@instant : Time::Instant?)
    end

    def self.unlimited : Deadline
      new(nil)
    end

    # Creates a finite deadline. A non-positive duration expires immediately.
    def self.after(span : Time::Span) : Deadline
      now = Time.instant
      return new(now) unless span.positive?

      new(now + span)
    rescue ex : OverflowError
      OpenTelemetry.handle_error(ex, "Deadline exceeds the monotonic clock range", severity: :warn)
      new(Time::Instant.new(Int64::MAX, 999_999_999))
    end

    # Converts a lifecycle timeout. Nil means unlimited.
    def self.from_timeout(timeout : Time::Span?) : Deadline
      timeout ? after(timeout) : unlimited
    end

    # Converts a configuration timeout. Nil and zero mean unlimited.
    def self.from_config(value : Time::Span?) : Deadline
      value && !value.zero? ? after(value) : unlimited
    end

    def unlimited? : Bool
      @instant.nil?
    end

    def expired? : Bool
      instant = @instant
      instant ? instant <= Time.instant : false
    end

    # Returns the remaining budget, clamped to zero after expiry. Nil means unlimited.
    def remaining : Time::Span?
      if instant = @instant
        now = Time.instant
        instant > now ? instant - now : Time::Span.zero
      end
    end

    # Returns the earlier finite deadline, if either one is finite.
    def min(other : Deadline) : Deadline
      instant = @instant
      other_instant = other.@instant
      return other unless instant
      return self unless other_instant

      instant <= other_instant ? self : other
    end
  end
end
