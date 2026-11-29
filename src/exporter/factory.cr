# Constructors for the built-in span exporters.
# Concurrency: independent calls construct independent exporters.
module OpenTelemetry::Exporter
  # Creates a built-in exporter. A literal variant accepts the selected exporter's
  # keyword arguments. A runtime variant uses the exporter's default options.
  macro new(variant = :otlp, **options, &block)
    {% if block %}
      {% raise "OpenTelemetry::Exporter.new does not accept a block. Pass options as keywords." %}
    {% end %}
    {% if variant.is_a?(SymbolLiteral) || variant.is_a?(StringLiteral) %}
      {% name = variant.id.stringify %}
      {% if name == "otlp" || name == "http" %}
        ::OpenTelemetry::Exporter::OTLP.new(**{{ options }})
      {% elsif name == "console" || name == "stdout" || name == "io" %}
        ::OpenTelemetry::Exporter::Console.new(**{{ options }})
      {% elsif name == "memory" %}
        ::OpenTelemetry::Exporter::InMemory.new(**{{ options }})
      {% elsif name == "null" %}
        ::OpenTelemetry::Exporter::Null.new(**{{ options }})
      {% else %}
        {% raise "Unknown OpenTelemetry exporter variant: #{variant}" %}
      {% end %}
    {% else %}
      {% unless options.empty? %}
        {% raise "OpenTelemetry exporter options require a literal variant" %}
      {% end %}
      ::OpenTelemetry::Exporter.from_name({{ variant }})
    {% end %}
  end

  # :nodoc:
  def self.from_name(variant : String | Symbol) : SDK::Trace::SpanExporter
    case variant.to_s
    when "otlp", "http"            then OTLP.new
    when "console", "stdout", "io" then Console.new
    when "memory"                  then InMemory.new
    when "null"                    then Null.new
    else
      OpenTelemetry.handle_error(message: "Unknown OpenTelemetry exporter variant #{variant.inspect}", severity: :warn)
      Null.new
    end
  end
end
