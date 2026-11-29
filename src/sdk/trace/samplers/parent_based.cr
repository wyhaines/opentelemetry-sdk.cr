module OpenTelemetry::SDK::Trace
  # Selects a delegate using the parent span's validity, locality, and sampled flag.
  # Concurrency: shutdown state is atomic and sampling is safe for concurrent use with concurrent-safe delegates.
  class ParentBasedSampler < Sampler
    @stopped = Atomic(Bool).new(false)

    protected def stopped? : Bool
      @stopped.get
    end

    def initialize(@root : Sampler, *, @remote_parent_sampled : Sampler = AlwaysOnSampler.new,
                   @remote_parent_not_sampled : Sampler = AlwaysOffSampler.new,
                   @local_parent_sampled : Sampler = AlwaysOnSampler.new,
                   @local_parent_not_sampled : Sampler = AlwaysOffSampler.new)
    end

    def should_sample(parent_context : Context, trace_id : OpenTelemetry::Trace::TraceId,
                      name : String, kind : OpenTelemetry::Trace::SpanKind,
                      attributes : Attributes, links : Indexable(OpenTelemetry::Trace::Link)) : SamplingResult
      with_parent(parent_context) do |parent|
        return SamplingResult.new(:drop, parent.trace_state) if stopped?

        delegate = if !parent.valid?
                     @root
                   elsif parent.remote?
                     parent.sampled? ? @remote_parent_sampled : @remote_parent_not_sampled
                   else
                     parent.sampled? ? @local_parent_sampled : @local_parent_not_sampled
                   end
        delegate.should_sample(parent_context, trace_id, name, kind, attributes, links)
      end
    end

    def description : String
      "ParentBased{root=#{describe_delegate(@root)}," \
      "remoteParentSampled=#{describe_delegate(@remote_parent_sampled)}," \
      "remoteParentNotSampled=#{describe_delegate(@remote_parent_not_sampled)}," \
      "localParentSampled=#{describe_delegate(@local_parent_sampled)}," \
      "localParentNotSampled=#{describe_delegate(@local_parent_not_sampled)}}"
    end

    # Shuts down each distinct delegate under the same deadline. Timeout takes precedence over failure.
    def shutdown(timeout : Time::Span? = 30.seconds) : SDK::Result
      return SDK::Result::Failure if @stopped.swap(true)

      deadline = SDK::Deadline.from_timeout(timeout)
      delegates = [@root, @remote_parent_sampled, @remote_parent_not_sampled, @local_parent_sampled, @local_parent_not_sampled]
      result = SDK::Result::Success
      delegates.uniq(&.object_id).each do |delegate|
        outcome = shutdown_delegate(delegate, deadline.remaining)
        result = outcome if outcome.timeout? || result.success?
      end
      result
    end
  end
end
