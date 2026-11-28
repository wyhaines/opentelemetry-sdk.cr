require "./spec_helper"

# Set the actual counter at wrap without exposing a deterministic seed in the SDK.
class OpenTelemetry::SDK::Trace::IdGenerator::Chronological
  def self.swap_span_counter_for_spec(seed : UInt64) : UInt64
    @@span_counter.swap(seed)
  end
end

private def collect_ids(&generate : -> T) : Array(Array(T)) forall T
  # Each worker owns one buffer. Join before reading it on the spec thread.
  batches = Array.new(4) { Array(T).new(250_000) }
  fill_batch = ->(batch : Array(T)) { 250_000.times { batch << generate.call } }
  {% if flag?(:execution_context) || (compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) && !flag?(:preview_mt)) %}
    workers = batches.map_with_index do |batch, index|
      Fiber::ExecutionContext::Isolated.new("id-generator-spec-#{index}") do
        fill_batch.call(batch)
      end
    end
    workers.each(&.wait)
  {% elsif flag?(:preview_mt) %}
    workers = batches.map do |batch|
      Thread.new do
        fill_batch.call(batch)
      end
    end
    workers.each(&.join)
  {% else %}
    # A single-threaded runtime doesn't support Crystal code on extra OS threads, so use fibers.
    done = Channel(Nil).new
    batches.each do |batch|
      spawn do
        fill_batch.call(batch)
        done.send(nil)
      end
    end
    batches.size.times { done.receive }
  {% end %}
  batches
end

describe SDKTrace::IdGenerator do
  {
    "random"        => SDKTrace::RandomIdGenerator.new,
    "chronological" => SDKTrace::IdGenerator::Chronological.new,
  }.each do |name, generator|
    it "generates one million distinct valid #{name} trace IDs on four threads" do
      ids = Set(APITrace::TraceId).new(initial_capacity: 1_000_000)
      collect_ids { generator.trace_id }.each { |batch| ids.concat(batch) }
      ids.size.should eq(1_000_000)
      ids.includes?(APITrace::TraceId::INVALID).should be_false
    end

    it "generates one million distinct valid #{name} span IDs on four threads" do
      ids = Set(APITrace::SpanId).new(initial_capacity: 1_000_000)
      collect_ids { generator.span_id }.each { |batch| ids.concat(batch) }
      ids.size.should eq(1_000_000)
      ids.includes?(APITrace::SpanId::INVALID).should be_false
    end
  end

  it "uses one chronological span counter across instances and skips zero at wrap" do
    klass = SDKTrace::IdGenerator::Chronological
    saved = klass.swap_span_counter_for_spec(UInt64::MAX)
    begin
      klass.new.span_id.to_u64.should eq(UInt64::MAX)
      klass.new.span_id.to_u64.should eq(1_u64)
      klass.new.span_id.to_u64.should eq(2_u64)
    ensure
      klass.swap_span_counter_for_spec(saved)
    end
  end

  it "starts a new counter sequence when reseeded" do
    klass = SDKTrace::IdGenerator::Chronological
    saved = klass.swap_span_counter_for_spec(41_u64)
    begin
      generator = klass.new
      generator.span_id.to_u64.should eq(41_u64)
      klass.reseed
      first = generator.span_id.to_u64
      first.should_not eq(42_u64)
      generator.span_id.to_u64.should eq(first == UInt64::MAX ? 1_u64 : first + 1)
    ensure
      klass.swap_span_counter_for_spec(saved)
    end
  end

  it "encodes the CSUUID timestamp layout and sorts fixed timestamps including a clock rollback" do
    timestamp = Time.utc(2026, 11, 28, 12, 0, 0) + 950.milliseconds
    suffix = "0123456789ab"
    first = CSUUID.new(timestamp, suffix)
    second = CSUUID.new(timestamp + 100.milliseconds, suffix)
    rollback = CSUUID.new(timestamp - 1.second, suffix)
    first.should be < second
    rollback.should be < first
    trace_id = APITrace::TraceId.from_bytes(first.bytes) || fail "expected a 16-byte trace ID"
    trace_id.hex.should eq("389fd980000ee29cb9400123456789ab")
    CSUUID.new(UUID.new(trace_id.bytes)).utc.should eq(timestamp)
  end

  it "uses a CSUUID wall timestamp for generated trace IDs" do
    before = Time.utc - 5.seconds
    trace_id = SDKTrace::IdGenerator::Chronological.new.trace_id
    timestamp = CSUUID.new(UUID.new(trace_id.bytes)).utc
    after = Time.utc + 5.seconds
    timestamp.should be >= before
    timestamp.should be <= after
  end
end
