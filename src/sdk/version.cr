module OpenTelemetry::SDK
  # Version of the SDK shard.
  VERSION = {{ read_file(__DIR__ + "/../../shard.yml").lines.find(&.starts_with?("version: ")).split[1] }}
end
