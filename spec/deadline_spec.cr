require "./spec_helper"

describe SDK::Deadline do
  it "picks the earliest finite deadline in either order" do
    unlimited = SDK::Deadline.unlimited
    sooner = SDK::Deadline.after(1.minute)
    later = SDK::Deadline.after(2.minutes)

    unlimited.min(sooner).should eq(sooner)
    sooner.min(unlimited).should eq(sooner)
    later.min(sooner).should eq(sooner)
    sooner.min(later).should eq(sooner)
    unlimited.min(unlimited).unlimited?.should be_true
  end

  it "treats nil and configuration zero as unlimited" do
    {SDK::Deadline.from_timeout(nil), SDK::Deadline.from_config(nil), SDK::Deadline.from_config(0.seconds)}.each do |deadline|
      deadline.unlimited?.should be_true
      deadline.expired?.should be_false
      deadline.remaining.should be_nil
    end
  end

  it "expires immediately for non-positive lifecycle timeouts" do
    {SDK::Deadline.after(-1.second), SDK::Deadline.from_timeout(0.seconds), SDK::Deadline.from_config(-1.second)}.each do |deadline|
      deadline.unlimited?.should be_false
      deadline.expired?.should be_true
      deadline.remaining.should eq(0.seconds)
    end
  end

  it "returns a decreasing, non-negative finite budget" do
    deadline = SDK::Deadline.after(1.minute)
    previous = deadline.remaining || fail "expected a finite budget"
    previous.should be > 0.seconds
    previous.should be <= 1.minute
    (deadline.remaining || fail "expected a finite budget").should be <= previous
  end

  it "keeps an unrepresentably distant deadline finite" do
    deadline = SDK::Deadline.after(Time::Span::MAX)
    deadline.unlimited?.should be_false
    deadline.expired?.should be_false
    (deadline.remaining || fail "expected a finite budget").should be > 1.day
    SDK::Deadline.after(Time::Span::MIN).remaining.should eq(0.seconds)
  end
end
