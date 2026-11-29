require "./spec_helper"

private class FixedClock < SDK::Clock
  def initialize(@time : Time)
  end

  getter reads = 0

  def now : Time
    @reads += 1
    @time
  end
end

describe SDK::Clock do
  it "does not read the SDK clock when ending a finished span again" do
    previous = SDK.clock
    clock = FixedClock.new(Time.utc(2026, 11, 28))
    SDK.clock = clock
    span = SDKTrace::TracerProvider.new.tracer("clock spec").start_span("span")
    span.end
    reads_at_end = clock.reads
    span.end
    clock.reads.should eq(reads_at_end)
  ensure
    SDK.clock = previous if previous
  end

  it "defaults to UTC wall time and supports installing a clock" do
    previous = SDK.clock
    previous.now.location.should eq(Time::Location::UTC)
    fixed = Time.utc(2026, 11, 28)
    begin
      SDK.clock = FixedClock.new(fixed)
      SDK.clock.now.should eq(fixed)
      SDK::Deadline.after(1.minute).expired?.should be_false
    ensure
      SDK.clock = previous
    end
  end
end
