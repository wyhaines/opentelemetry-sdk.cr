require "./context/key"
require "splay_tree_map"

module OpenTelemetry
  struct Context < OpenTelemetry::API::AbstractContext
    alias ContextContainer = SplayTreeMap(String, String)

    getter object_id : CSUUID = CSUUID.unique

    def self.stack
      Fiber.current.context_stack
    end

    def self.current
      if stack.empty?
        stack << Context.new
      end
      stack.last
    end

    def self.create_key
      Key.new
    end

    def self.create_key(name)
      Key.new(name)
    end

    def self.attach(context : Context)
      stack << context
      context.object_id
    end

    def self.attach(entries)
      attach(Context.new(entries))
    end

    # Restores the previous Context associated with the current Fiber.
    # The supplied token is used to check if the call to detach is balanced
    # with a corresponding attach call.
    def self.detach(token)
      context = stack.pop?
      context ? context.object_id == token : false
    end

    def self.attach(context : Context, &)
      token = attach(context)
      yield context
    ensure
      detach(token)
    end

    def self.attach(entries, &)
      attach(Context.new(entries)) { |ctx| yield ctx }
    end

    # Executes a block with ctx as the current context. It restores
    # the previous context upon exiting.
    def self.with(context : Context, &)
      attach(context) { |ctx| yield ctx }
    end

    # Executes a block with key set to value in a copy of the current context.
    def self.with(key, value, &)
      context = Context.new(current.entries)
      context[entry_key(key)] = value.to_s
      attach(context) { |ctx| yield ctx, value }
    end

    # Executes a block with values merged into a copy of the current context.
    def self.with(values, &)
      context = Context.new(current.entries)
      values.each do |key, value|
        context[entry_key(key)] = value.to_s
      end
      attach(context) { |ctx| yield ctx, values }
    end

    # A `Key` is stored under its name, so `Key#get` can find it.
    private def self.entry_key(key) : String
      key.is_a?(Key) ? key.name : key.to_s
    end

    def self.[](key)
      current[key]
    end

    def self.[]?(key)
      current[key]?
    end

    def self.value(key)
      self[key]
    end

    def self.value?(key)
      self[key]?
    end

    def self.[]=(key, value)
      current[key] = value
    end

    def self.set_value(key, value)
      self[key] = value
    end

    def self.clear
      stack.clear
    end

    def initialize
      @entries = ContextContainer.new
    end

    def initialize(entries : ContextContainer)
      @entries = entries.dup
    end

    def initialize(entries)
      @entries = ContextContainer.new

      entries.each do |k, v|
        @entries[k.to_s] = v.to_s
      end
    end

    def value(key)
      self[key]
    end

    def value?(key)
      self[key]?
    end

    def [](key)
      @entries[key]
    end

    def []?(key)
      @entries[key]?
    end

    def set_value(key, value)
      self[key] = value
    end

    def []=(key, value)
      @entries[key] = value
    end

    def entries
      @entries
    end

    def merge(other_entries)
      @entries = @entries.merge(other_entries)
    end
  end
end
