require "sync/mutex"

module OpenTelemetry::SDK::Trace
  # A span processors can read and enrich during OnStart.
  # Concurrency: getters are individually coherent. Use #to_span_data to read all fields together.
  abstract class ReadWriteSpan < OpenTelemetry::Trace::Span
    include ReadableSpan

    def attribute?(key : String) : AnyValue?
      attributes[key]?
    rescue ex
      OpenTelemetry.handle_error(ex, "Could not read span attribute")
      nil
    end
  end

  private class SpanImpl < ReadWriteSpan
    @lock = Sync::Mutex.new(:unchecked)
    @attributes : Attributes::Builder
    @events = [] of Event
    @links = [] of LinkData
    @status : OpenTelemetry::Trace::Status = OpenTelemetry::Trace::Status::UNSET
    @dropped_attributes_count = 0_u32
    @dropped_events_count = 0_u32
    @dropped_links_count = 0_u32
    @limited = false
    @finished : SpanData?

    getter kind : OpenTelemetry::Trace::SpanKind
    getter span_context : OpenTelemetry::Trace::SpanContext
    getter parent_span_context : OpenTelemetry::Trace::SpanContext
    getter start_time : Time
    getter resource : Resources::Resource
    getter instrumentation_scope : InstrumentationScope

    def initialize(@provider : TracerProvider, @instrumentation_scope : InstrumentationScope, @limits : SpanLimits,
                   @name : String, @kind : OpenTelemetry::Trace::SpanKind,
                   @span_context : OpenTelemetry::Trace::SpanContext,
                   @parent_span_context : OpenTelemetry::Trace::SpanContext, @start_time : Time,
                   attributes : Attributes, links : Array(OpenTelemetry::Trace::Link))
      @resource = @provider.resource
      builder, @dropped_attributes_count, @limited = limit_attributes(attributes, @limits.attribute_count_limit)
      @attributes = builder
      links.each { |link| append_link(link) }
    end

    def name : String
      @lock.synchronize { @name }
    end

    def end_time : Time?
      @lock.synchronize { @finished.try(&.end_time) }
    end

    def ended? : Bool
      @lock.synchronize { !@finished.nil? }
    end

    def recording? : Bool
      !ended?
    end

    def attributes : Attributes
      @lock.synchronize { @finished.try(&.attributes) || live_attributes }
    end

    def events : ReadOnlyList(Event)
      @lock.synchronize { @finished.try(&.events) || ReadOnlyList(Event).new(@events) }
    end

    def links : ReadOnlyList(LinkData)
      @lock.synchronize { @finished.try(&.links) || ReadOnlyList(LinkData).new(@links) }
    end

    def status : OpenTelemetry::Trace::Status
      @lock.synchronize { @status }
    end

    def dropped_attributes_count : UInt32
      @lock.synchronize { @dropped_attributes_count }
    end

    def dropped_events_count : UInt32
      @lock.synchronize { @dropped_events_count }
    end

    def dropped_links_count : UInt32
      @lock.synchronize { @dropped_links_count }
    end

    def to_span_data : SpanData
      @lock.synchronize do
        @finished || snapshot(nil, live_attributes, ReadOnlyList(Event).new(@events), ReadOnlyList(LinkData).new(@links))
      end
    end

    def do_set_attribute(key : String, value : AnyValue) : Nil
      return if key.empty?

      @lock.synchronize do
        return if @finished
        if @attributes.size < @limits.attribute_count_limit || @attributes.has_key?(key)
          limited_value, changed = limit_value(value, @limits.attribute_value_depth_limit)
          @attributes[key] = limited_value
          @limited ||= changed
        else
          @dropped_attributes_count &+= 1_u32
          @limited = true
        end
      end
    end

    def do_add_event(name : String, attributes : Attributes, timestamp : Time?) : Nil
      time = timestamp || SDK.span_timestamp
      @lock.synchronize do
        return if @finished
        if @events.size >= @limits.event_count_limit
          @dropped_events_count &+= 1_u32
          @limited = true
        else
          builder, dropped, limited = limit_attributes(attributes, @limits.attribute_per_event_count_limit)
          @events << Event.new(name, time, builder.build, dropped)
          @limited ||= limited
        end
      end
    end

    def do_add_link(link : OpenTelemetry::Trace::Link) : Nil
      @lock.synchronize { append_link(link) unless @finished }
    end

    def do_set_status(status : OpenTelemetry::Trace::Status) : Nil
      @lock.synchronize do
        @status = status unless @finished || @status.code.ok? || status.code.unset?
      end
    end

    def do_update_name(name : String) : Nil
      @lock.synchronize { @name = name unless @finished }
    end

    def do_end(end_time : Time?) : Nil
      return if end_time.nil? && ended?

      time = end_time || SDK.span_timestamp
      data, limited = @lock.synchronize do
        return if @finished

        data = snapshot(time, @attributes.build,
          ReadOnlyList(Event).take_ownership(@events), ReadOnlyList(LinkData).take_ownership(@links))
        @finished = data
        {data, @limited}
      end
      if limited
        OpenTelemetry.handle_error(message: "Span exceeded recording limits", severity: :warn)
      end
      @provider.span_ended(data)
    end

    private def append_link(link : OpenTelemetry::Trace::Link) : Nil
      if @links.size >= @limits.link_count_limit
        @dropped_links_count &+= 1_u32
        @limited = true
      else
        builder, dropped, limited = limit_attributes(link.attributes, @limits.attribute_per_link_count_limit)
        @links << LinkData.new(link.span_context, builder.build, dropped)
        @limited ||= limited
      end
    end

    private def snapshot(end_time, attributes, events, links) : SpanData
      SpanData.new(
        name: @name, kind: @kind, span_context: @span_context, parent_span_context: @parent_span_context,
        start_time: @start_time, end_time: end_time, resource: @resource, instrumentation_scope: @instrumentation_scope,
        attributes: attributes, events: events, links: links, status: @status,
        dropped_attributes_count: @dropped_attributes_count, dropped_events_count: @dropped_events_count,
        dropped_links_count: @dropped_links_count
      )
    end

    # The API builder transfers ownership on build. Give live writes a fresh copy.
    private def live_attributes : Attributes
      saved = @attributes.build
      @attributes.merge(saved)
      saved
    end

    private def limit_attributes(attributes : Attributes, count : Int32) : {Attributes::Builder, UInt32, Bool}
      builder = Attributes::Builder.new
      dropped = 0_u32
      limited = false
      attributes.each do |key, value|
        if builder.size >= count
          dropped &+= 1_u32
        else
          retained, changed = limit_value(value, @limits.attribute_value_depth_limit)
          builder[key] = retained
          limited ||= changed
        end
      end
      {builder, dropped, limited || dropped > 0}
    end

    private def limit_value(value : AnyValue, depth : Int32) : {AnyValue, Bool}
      length = @limits.attribute_value_length_limit
      case value.kind
      when .string?
        if length && (text = value.as_s?) && text.size > length
          return {AnyValue.new(text[0, length]), true}
        end
      when .bytes?
        if length && value.size > length && (bytes = value.as_bytes?)
          return {AnyValue.new(bytes[0, length]), true}
        end
      when .array?
        return limit_array(value, depth)
      when .map?
        return limit_map(value, depth)
      end
      {value, false}
    end

    private def limit_array(value : AnyValue, depth : Int32) : {AnyValue, Bool}
      return {AnyValue::EMPTY, true} if depth.zero?

      elements = [] of AnyValue
      limited = false
      value.each_element do |element|
        retained, changed = limit_value(element, depth - 1)
        elements << retained
        limited ||= changed
      end
      limited ? {AnyValue.new(elements), true} : {value, false}
    end

    private def limit_map(value : AnyValue, depth : Int32) : {AnyValue, Bool}
      return {AnyValue::EMPTY, true} if depth.zero?

      entries = {} of String => AnyValue
      limited = false
      value.each_entry do |key, element|
        retained, changed = limit_value(element, depth - 1)
        entries[key] = retained
        limited ||= changed
      end
      limited ? {AnyValue.new(entries), true} : {value, false}
    end
  end
end
