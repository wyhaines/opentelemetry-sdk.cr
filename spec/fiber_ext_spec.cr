require "./spec_helper"

describe Fiber do
  it "compares and sorts fibers by object ID" do
    first = Fiber.new { }
    second = Fiber.new { }
    (first <=> first).should eq 0
    (first <=> second).should eq(first.object_id <=> second.object_id)
    [second, first].sort.should eq [first, second].sort_by(&.object_id)
  end
end
