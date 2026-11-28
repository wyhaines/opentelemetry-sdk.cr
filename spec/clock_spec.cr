require "./spec_helper"

private class FixedClock < SDK::Clock
  def initialize(@time : Time)
  end

  def now : Time
    @time
  end
end

describe SDK::Clock do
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
