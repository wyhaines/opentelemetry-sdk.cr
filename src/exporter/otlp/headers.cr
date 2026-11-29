class OpenTelemetry::Exporter::OTLP
  private module Headers
    private RESERVED = %w[Content-Type Content-Encoding Content-Length Host User-Agent Accept-Encoding Transfer-Encoding]

    def self.build(code : Hash(String, String)?, protocol : Protocol, compression : Compression,
                   user_agent_product : String?, env) : HTTP::Headers
      headers = HTTP::Headers.new
      if code
        code.each do |key, value|
          unless assign(headers, key, value)
            OpenTelemetry.handle_error(message: "Invalid OTLP header #{key.inspect}", severity: :warn)
          end
        end
      else
        read_env(headers, env)
      end
      RESERVED.each { |key| headers.delete(key) }

      headers["Content-Type"] = protocol.http_json? ? "application/json" : "application/x-protobuf"
      headers["Accept-Encoding"] = "identity"
      headers["Content-Encoding"] = "gzip" if compression.gzip?

      agent = "OTel-OTLP-Exporter-Crystal/#{SDK::VERSION}"
      if product = user_agent_product.presence
        if headers.valid_value?(product)
          agent = "#{product} #{agent}"
        else
          OpenTelemetry.handle_error(message: "Invalid OTLP User-Agent product #{product.inspect}", severity: :warn)
        end
      end
      headers["User-Agent"] = agent
      headers
    end

    private def self.read_env(headers, env) : Nil
      name = "OTEL_EXPORTER_OTLP_TRACES_HEADERS"
      unless raw = SDK::Env.string(name, env)
        name = "OTEL_EXPORTER_OTLP_HEADERS"
        raw = SDK::Env.string(name, env)
      end
      return unless raw

      raw.split(',') do |member|
        key, separator, value = member.partition('=')
        if !separator.empty? && (decoded_key = decode(key.strip(" \t"))) &&
           (decoded_value = decode(value.strip(" \t"))) && assign(headers, decoded_key, decoded_value)
          next
        end
        label = separator.empty? ? "" : " #{key.strip(" \t").inspect}"
        OpenTelemetry.handle_error(message: "Invalid #{name} header#{label}", severity: :warn)
      end
    end

    private def self.assign(headers, key, value) : Bool
      # Crystal 1.19 validates header values when assigning but accepts invalid names.
      return false unless key.matches?(/\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/) && headers.valid_value?(value)

      headers[key] = value
      true
    end

    private def self.decode(value : String) : String?
      return if value.matches?(/%(?![0-9a-fA-F]{2})/)

      decoded = URI.decode(value)
      decoded if decoded.valid_encoding?
    end
  end
end
