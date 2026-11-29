class OpenTelemetry::Exporter::OTLP
  private class Attempt
    private enum State
      Running
      Abandoned
      Finished
    end

    @state = Atomic(State).new(State::Running)
    @raw : Atomic(TCPSocket?)
    @outcome = Channel({Outcome, Connection?}).new(1)

    getter idle : Connection?
    property? response_started = false

    def initialize(@deadline : SDK::Deadline, @idle : Connection?)
      @raw = Atomic(TCPSocket?).new(@idle.try(&.raw))
    end

    def remaining! : Time::Span?
      remaining = @deadline.remaining
      if !@state.get.running? || remaining.try(&.zero?)
        raise IO::TimeoutError.new("OTLP attempt cancelled or deadline exceeded")
      end
      remaining
    end

    # Publish before connect or TLS can block. An abort racing publication either
    # takes the socket itself or leaves it here for the attempt to close.
    def publish(raw : TCPSocket) : Nil
      @raw.set(raw)
      remaining!
    end

    # Transfers raw-socket ownership from a finished attempt to the idle slot.
    def release_raw : TCPSocket?
      @raw.swap(nil)
    end

    def close_raw : Nil
      self.class.close_raw(release_raw)
    end

    def self.close_raw(raw : TCPSocket?) : Nil
      raw.try &.close
    rescue IO::Error
      nil
    end

    def abandon : Bool
      _, won = @state.compare_and_set(State::Running, State::Abandoned)
      if won
        close_raw
        @outcome.close
      end
      won
    end

    def run(& : -> {Outcome, Connection?}) : Nil
      outcome, connection = yield
      _, won = @state.compare_and_set(State::Running, State::Finished)
      if won
        close_raw unless connection
        @outcome.send({outcome, connection})
      else
        close_raw
      end
    end

    def wait : {Outcome, Connection?}?
      if remaining = @deadline.remaining
        select
        when result = @outcome.receive?
          result
        when timeout(remaining)
          @outcome.receive? unless abandon
        end
      else
        @outcome.receive?
      end
    end
  end
end
