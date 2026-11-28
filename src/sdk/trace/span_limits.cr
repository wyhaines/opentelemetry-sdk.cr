# Sampling, limits, and immutable span data for the tracing SDK.
# Concurrency: component types document their own guarantees.
module OpenTelemetry::SDK::Trace
  # Configuration for the amount of data a recording span can retain.
  # Concurrency: immutable and safe to share.
  struct SpanLimits
    private DEFAULT_COUNT = 128
    private DEFAULT_DEPTH =  64

    getter attribute_count_limit : Int32
    getter attribute_value_length_limit : Int32?
    getter attribute_value_depth_limit : Int32
    getter event_count_limit : Int32
    getter link_count_limit : Int32
    getter attribute_per_event_count_limit : Int32
    getter attribute_per_link_count_limit : Int32

    def initialize(*, attribute_count_limit : Int32 = DEFAULT_COUNT, attribute_value_length_limit : Int32? = nil,
                   attribute_value_depth_limit : Int32 = DEFAULT_DEPTH, event_count_limit : Int32 = DEFAULT_COUNT,
                   link_count_limit : Int32 = DEFAULT_COUNT, attribute_per_event_count_limit : Int32 = DEFAULT_COUNT,
                   attribute_per_link_count_limit : Int32 = DEFAULT_COUNT)
      @attribute_count_limit = valid_limit("attribute_count_limit", attribute_count_limit, DEFAULT_COUNT)
      @attribute_value_length_limit = valid_limit("attribute_value_length_limit", attribute_value_length_limit, nil)
      @attribute_value_depth_limit = valid_limit("attribute_value_depth_limit", attribute_value_depth_limit, DEFAULT_DEPTH)
      @event_count_limit = valid_limit("event_count_limit", event_count_limit, DEFAULT_COUNT)
      @link_count_limit = valid_limit("link_count_limit", link_count_limit, DEFAULT_COUNT)
      @attribute_per_event_count_limit = valid_limit("attribute_per_event_count_limit", attribute_per_event_count_limit, DEFAULT_COUNT)
      @attribute_per_link_count_limit = valid_limit("attribute_per_link_count_limit", attribute_per_link_count_limit, DEFAULT_COUNT)
    end

    # Model-specific values beat general values. Unset or invalid values fall back to *base*.
    def self.from_env(env = ENV, base : SpanLimits = new) : SpanLimits
      new(
        attribute_count_limit: Env.integer("OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT", env) ||
                               Env.integer("OTEL_ATTRIBUTE_COUNT_LIMIT", env) || base.attribute_count_limit,
        attribute_value_length_limit: Env.integer("OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT", env) ||
                                      Env.integer("OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT", env) || base.attribute_value_length_limit,
        attribute_value_depth_limit: base.attribute_value_depth_limit,
        event_count_limit: Env.integer("OTEL_SPAN_EVENT_COUNT_LIMIT", env) || base.event_count_limit,
        link_count_limit: Env.integer("OTEL_SPAN_LINK_COUNT_LIMIT", env) || base.link_count_limit,
        attribute_per_event_count_limit: Env.integer("OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT", env) || base.attribute_per_event_count_limit,
        attribute_per_link_count_limit: Env.integer("OTEL_LINK_ATTRIBUTE_COUNT_LIMIT", env) || base.attribute_per_link_count_limit,
      )
    end

    private def valid_limit(name, value, fallback)
      return value unless value && value < 0

      OpenTelemetry.handle_error(message: "Invalid #{name} value #{value}", severity: :warn)
      fallback
    end
  end
end
