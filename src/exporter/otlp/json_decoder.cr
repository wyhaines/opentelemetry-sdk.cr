require "json"
require "../../proto/trace_service.pb"
require "../../proto/google_rpc_status.pb"

class OpenTelemetry::Exporter::OTLP
  # :nodoc:
  # Internal codec outside the SDK 1.0 API.
  # Reads OTLP/HTTP success responses and status messages from JSON.
  # Concurrency: stateless and safe for concurrent use with separate inputs.
  module JsonDecoder
    private alias Response = ::OpenTelemetry::Proto::Collector::Trace::V1::ExportTraceServiceResponse
    private alias PartialSuccess = ::OpenTelemetry::Proto::Collector::Trace::V1::ExportTracePartialSuccess

    # Returns nil for malformed responses. The transport decides how to report them.
    def self.decode_response(body : String | IO) : Response?
      json = JSON::PullParser.new(body)
      partial = nil
      json.read_object do |key|
        if key == "partialSuccess"
          partial = read_partial_success(json)
        else
          json.skip
        end
      end
      Response.new(partial_success: partial) if json.kind.eof?
    rescue
      nil
    end

    # Reads the status code and message. The transport handles HTTP response classification.
    def self.decode_status(body : String | IO) : ::OpenTelemetry::Proto::Google::Rpc::Status?
      json = JSON::PullParser.new(body)
      code = nil
      message = nil
      json.read_object do |key|
        case key
        when "code"    then code = read_integer(json).try(&.to_i32)
        when "message" then message = json.read_string_or_null
        else                json.skip
        end
      end
      ::OpenTelemetry::Proto::Google::Rpc::Status.new(code: code, message: message) if json.kind.eof?
    rescue
      nil
    end

    private def self.read_partial_success(json : JSON::PullParser) : PartialSuccess?
      return if json.read_null?

      rejected_spans = nil
      error_message = nil
      json.read_object do |key|
        case key
        when "rejectedSpans" then rejected_spans = read_integer(json)
        when "errorMessage"  then error_message = json.read_string_or_null
        else                      json.skip
        end
      end
      PartialSuccess.new(rejected_spans: rejected_spans, error_message: error_message)
    end

    private def self.read_integer(json : JSON::PullParser) : Int64?
      case json.kind
      when .null?   then json.read_null
      when .int?    then json.read_int
      when .float?  then parse_integer(json.read_raw)
      when .string? then parse_integer(json.read_string)
      else               raise ArgumentError.new("Expected an OTLP integer")
      end
    end

    # Normalize decimal and exponent notation without a float conversion.
    private def self.parse_integer(text : String) : Int64
      if value = text.to_i64?(whitespace: false)
        return value
      end

      parts = /\A(-?)([0-9]+)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/.match(text)
      raise ArgumentError.new("Expected an OTLP integer") unless parts

      fraction = parts[3]? || ""
      digits = (parts[2] + fraction).lstrip('0')
      return 0_i64 if digits.empty?

      exponent = parts[4]?.try(&.to_i64) || 0_i64
      scale = exponent.to_i128 - fraction.bytesize
      if scale.negative?
        trailing_zeroes = digits.bytesize - digits.rstrip('0').bytesize
        raise ArgumentError.new("Expected an integral OTLP value") if scale < -trailing_zeroes

        digits = digits.byte_slice(0, (digits.bytesize + scale).to_i)
      else
        raise OverflowError.new if digits.bytesize + scale > 19

        digits += "0" * scale.to_i
      end
      (parts[1] + digits).to_i64
    end
  end
end
