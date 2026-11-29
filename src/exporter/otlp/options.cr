class OpenTelemetry::Exporter::OTLP
  # OTLP/HTTP request and response encoding.
  # Concurrency: immutable.
  enum Protocol
    HttpProtobuf
    HttpJson
  end

  # Compression applied to the encoded OTLP/HTTP request body.
  # Concurrency: immutable.
  enum Compression
    None
    Gzip
  end

  private class Options
    private DEFAULT_ENDPOINT = "http://localhost:4318/v1/traces"
    private PROTOCOLS        = {
      "http/protobuf" => Protocol::HttpProtobuf,
      "http/json"     => Protocol::HttpJson,
    }
    private COMPRESSIONS = {"none" => Compression::None, "gzip" => Compression::Gzip}

    getter endpoint : URI
    getter protocol : Protocol
    getter compression : Compression
    getter timeout : Time::Span
    getter headers : HTTP::Headers
    getter certificate : String?
    getter client_key : String?
    getter client_certificate : String?
    getter max_request_size : Int32
    getter max_response_size : Int32
    getter error : String?

    def initialize(endpoint, headers, protocol, compression, timeout, certificate, client_key, client_certificate,
                   @max_request_size, @max_response_size, user_agent_product, env)
      @endpoint, @error = resolve_endpoint(endpoint, env)
      @protocol = protocol || resolve_protocol(env)
      @compression = compression || SDK::Env.enum("OTEL_EXPORTER_OTLP_TRACES_COMPRESSION", COMPRESSIONS, env) ||
                     SDK::Env.enum("OTEL_EXPORTER_OTLP_COMPRESSION", COMPRESSIONS, env) || Compression::None
      @timeout = timeout || resolve_timeout(env)
      @certificate = certificate || env_path("CERTIFICATE", env)
      @client_key = client_key || env_path("CLIENT_KEY", env)
      @client_certificate = client_certificate || env_path("CLIENT_CERTIFICATE", env)
      @headers = Headers.build(headers, @protocol, @compression, user_agent_product, env)
      @error ||= "OTLP request and response size limits must be non-negative" if @max_request_size < 0 || @max_response_size < 0
    end

    def tls? : Bool
      @endpoint.scheme.try(&.downcase) == "https"
    end

    def port : Int32
      @endpoint.port || (tls? ? 443 : 80)
    end

    def hostname : String
      @endpoint.hostname || raise ArgumentError.new("OTLP endpoint has no hostname")
    end

    def host_header : String
      host = @endpoint.host || raise ArgumentError.new("OTLP endpoint has no host")
      host = "[#{host}]" if host.includes?(':') && !host.starts_with?('[')
      port == (tls? ? 443 : 80) ? host : "#{host}:#{port}"
    end

    private def env_path(suffix : String, env) : String?
      {"OTEL_EXPORTER_OTLP_TRACES_#{suffix}", "OTEL_EXPORTER_OTLP_#{suffix}"}.each do |name|
        next unless value = SDK::Env.string(name, env)
        return value if readable_file?(value)

        OpenTelemetry.handle_error(message: "Invalid #{name} value #{value.inspect}", severity: :warn)
      end
      nil
    end

    private def readable_file?(path : String) : Bool
      !path.includes?('\0') && File.info?(path).try(&.file?) == true && File::Info.readable?(path)
    rescue File::Error | ArgumentError
      false
    end

    private def resolve_endpoint(endpoint : (String | URI)?, env) : {URI, String?}
      if endpoint
        uri = parse_endpoint(endpoint)
        return {uri, nil} if uri
        return {URI.new, "Invalid OTLP endpoint #{endpoint.inspect}"}
      end

      {"OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "OTEL_EXPORTER_OTLP_ENDPOINT"}.each_with_index do |name, index|
        next unless value = SDK::Env.string(name, env)
        if uri = parse_endpoint(value)
          if index == 1
            uri.path += "/" unless uri.path.ends_with?('/')
            uri.path += "v1/traces"
          end
          return {uri, nil}
        end
        OpenTelemetry.handle_error(message: "Invalid #{name} value #{value.inspect}", severity: :warn)
      end

      {URI.parse(DEFAULT_ENDPOINT), nil}
    end

    private def parse_endpoint(value : String | URI) : URI?
      uri = value.is_a?(URI) ? value.dup : URI.parse(value)
      return unless uri.scheme.try(&.downcase).in?("http", "https")
      return unless host = uri.hostname.presence
      return if host.each_byte.any? { |byte| byte <= 32 || byte == 127 }
      return unless (uri.port || 1).in?(1..65_535)

      uri.path = "/" if uri.path.empty?
      return unless valid_path?(uri.path)

      uri
    rescue URI::Error | ArgumentError | OverflowError
      nil
    end

    private def valid_path?(path : String) : Bool
      path.starts_with?('/') && path.each_byte.none? { |byte| byte <= 32 || byte == 127 }
    end

    private def resolve_timeout(env) : Time::Span
      SDK::Env.timeout("OTEL_EXPORTER_OTLP_TRACES_TIMEOUT", env) ||
        SDK::Env.timeout("OTEL_EXPORTER_OTLP_TIMEOUT", env) || 10.seconds
    end

    private def resolve_protocol(env) : Protocol
      {"OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", "OTEL_EXPORTER_OTLP_PROTOCOL"}.each do |name|
        next unless value = SDK::Env.string(name, env)
        key = value.downcase
        if protocol = PROTOCOLS[key]?
          return protocol
        end
        if key == "grpc"
          OpenTelemetry.handle_error(message: "#{name}=#{value.inspect}: grpc is not supported", severity: :warn)
        else
          OpenTelemetry.handle_error(message: "Invalid #{name} value #{value.inspect}", severity: :warn)
        end
      end
      Protocol::HttpProtobuf
    end
  end
end
