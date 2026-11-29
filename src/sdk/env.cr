require "uri"

module OpenTelemetry::SDK
  # Typed readers for OpenTelemetry environment variables.
  # Concurrency: stateless. A caller-supplied environment must support concurrent reads.
  module Env
    # Treats an empty environment value as unset.
    def self.string(name : String, env = ENV) : String?
      value = env[name]?
      return if value.nil? || value.empty?
      return value if value.valid_encoding?

      warn_invalid(name, value)
      nil
    rescue ex
      OpenTelemetry.handle_error(otlp_headers?(name) ? nil : ex, "Could not read #{name}", severity: :warn)
      nil
    end

    def self.boolean(name : String, env = ENV) : Bool?
      return unless value = string(name, env)

      case value.downcase
      when "true"  then true
      when "false" then false
      else
        warn_invalid(name, value)
        false
      end
    end

    def self.integer(name : String, env = ENV, *, minimum : Int32 = 0) : Int32?
      return unless value = string(name, env)

      parsed = value.to_i32?
      return parsed if parsed && parsed >= minimum

      warn_invalid(name, value)
      nil
    end

    # Reads a finite sampling ratio in the inclusive range 0 to 1.
    def self.ratio(name : String, env = ENV) : Float64?
      return unless value = string(name, env)

      parsed = value.to_f64?
      return parsed if parsed && parsed >= 0.0 && parsed <= 1.0

      warn_invalid(name, value)
      nil
    end

    def self.duration(name : String, env = ENV) : Time::Span?
      integer(name, env).try(&.milliseconds)
    end

    # Keeps an explicit zero so a configured unlimited timeout can override a finite default.
    def self.timeout(name : String, env = ENV) : Time::Span?
      duration(name, env)
    end

    # Matches a value against the lowercase names in *choices*.
    def self.enum(name : String, choices : Hash(String, T), env = ENV) : T? forall T
      return unless value = string(name, env)

      key = value.downcase
      choices.fetch(key) do
        warn_invalid(name, value)
        nil
      end
    end

    # Reads comma-separated enumeration names, preserving the order of first occurrence.
    def self.list(name : String, env = ENV) : Array(String)?
      string(name, env).try { |value| list_members(value) }
    end

    # Ignores unsupported members and falls back when the list has no valid names.
    def self.list(name : String, env = ENV, *, choices : Enumerable(String)) : Array(String)?
      return unless value = string(name, env)

      members = list_members(value)
      if members.empty? || !members.all? { |member| choices.includes?(member) }
        warn_invalid(name, value)
        members.select! { |member| choices.includes?(member) }
      end
      members unless members.empty?
    end

    # Reads percent-encoded key-value pairs. A malformed entry invalidates the whole value.
    def self.key_value_list(name : String, env = ENV) : Hash(String, String)?
      return unless value = string(name, env)

      pairs = {} of String => String
      value.split(',').each do |pair|
        raw_key, separator, raw_value = pair.partition('=')
        key = decode_component(raw_key.strip)
        decoded_value = decode_component(raw_value.strip)
        if separator.empty? || raw_value.includes?('=') || !key || key.empty? || !decoded_value
          warn_invalid(name, value)
          return
        end

        pairs[key] = decoded_value
      end
      pairs
    end

    private def self.list_members(value : String) : Array(String)
      value.downcase.split(',').map!(&.strip).reject!(&.empty?).uniq!
    end

    private def self.decode_component(value : String) : String?
      # URI.decode leaves malformed percent escapes in place.
      return if value.matches?(/%(?![0-9a-fA-F]{2})/)

      decoded = URI.decode(value)
      decoded if decoded.valid_encoding?
    end

    private def self.warn_invalid(name : String, value : String) : Nil
      detail = otlp_headers?(name) ? "" : " #{value.inspect}"
      OpenTelemetry.handle_error(message: "Invalid #{name} value#{detail}", severity: :warn)
    end

    private def self.otlp_headers?(name : String) : Bool
      name.starts_with?("OTEL_EXPORTER_OTLP_") && name.ends_with?("HEADERS")
    end
  end
end
