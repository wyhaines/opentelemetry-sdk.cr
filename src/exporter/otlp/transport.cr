class OpenTelemetry::Exporter::OTLP
  private class Transport
    private alias Response = ::OpenTelemetry::Proto::Collector::Trace::V1::ExportTraceServiceResponse
    private alias Status = ::OpenTelemetry::Proto::Google::Rpc::Status

    def initialize(@options : Options)
    end

    def send(connection : Connection, payload : Bytes, attempt : Attempt) : {Outcome, Connection?}
      request = HTTP::Request.new("POST", @options.request_target, @options.headers, payload)
      request.headers["Host"] = @options.host_header
      request.content_length = payload.size.to_i64

      connection.post(request, attempt) do |response|
        read_response(response, connection, attempt, request.keep_alive?)
      end
    end

    private def read_response(response, connection, attempt, keep_alive) : {Outcome, Connection?}
      attempt.remaining!
      status = response.status_code
      if unsupported_encoding?(response.headers)
        return {classify(status, response.headers), nil}
      end

      io = response.body_io?
      reusable = keep_alive && response.keep_alive?
      if status.in?(201..299)
        # Unexpected bodies on other successful statuses need no decoding.
        return {Outcome.new(success: true), reusable && empty_body?(io) ? connection : nil}
      end

      body = io ? read_body(io, connection.raw, attempt) : Bytes.empty
      unless body
        message = "OTLP HTTP #{status} response exceeds #{@options.max_response_size} bytes"
        return {Outcome.new(message: message), nil}
      end

      attempt.remaining!
      outcome = classify(status, response.headers, body)
      reusable = reusable && outcome.success? && !io.is_a?(HTTP::UnknownLengthContent)
      {outcome, reusable ? connection : nil}
    rescue ex : IO::Error
      status = response.status_code
      {Outcome.new(retryable: Retry.retryable?(status), retry_after: Retry.after(status, response.headers),
        message: "Could not read OTLP HTTP #{status} response body", exception: ex), nil}
    end

    private def unsupported_encoding?(headers : HTTP::Headers) : Bool
      encoding = headers["Content-Encoding"]?
      !!encoding && encoding.strip(" \t").compare("identity", case_insensitive: true) != 0
    end

    private def empty_body?(io : IO?) : Bool
      io.nil? || (io.is_a?(IO::Sized) && io.read_remaining.zero?)
    end

    private def read_body(io : IO, raw : TCPSocket, attempt : Attempt) : Bytes?
      limit = @options.max_response_size
      if io.is_a?(IO::Sized)
        return if io.read_remaining > limit
        initial_size = io.read_remaining.to_i
      else
        initial_size = Math.min(limit, 4096)
      end

      buffer = Bytes.new(initial_size)
      count = 0
      loop do
        raw.read_timeout = attempt.remaining!
        if count == buffer.size
          break unless byte = io.read_byte
          return if count == limit

          expanded = Bytes.new(Math.min(limit, Math.max(4096, buffer.size.to_i64 * 2)).to_i)
          buffer.copy_to(expanded)
          buffer = expanded
          buffer[count] = byte
          count += 1
        else
          read = io.read(buffer[count..])
          break if read == 0
          count += read
        end
      end

      if io.is_a?(IO::Sized) && io.read_remaining > 0
        raise IO::EOFError.new("Truncated OTLP response body")
      end
      buffer[0, count]
    end

    private def classify(status : Int32, headers : HTTP::Headers, body : Bytes? = nil) : Outcome
      if status == 200
        return Outcome.new(success: true) if body.nil? || body.empty?
        return Outcome.new(success: true, message: "Could not decode OTLP HTTP 200 response") unless response = decode_response(body)
        return Outcome.new(success: true) unless partial = response.partial_success

        rejected = partial.rejected_spans || 0
        detail = diagnostic_detail(partial.error_message)
        return Outcome.new(success: true) if rejected <= 0 && detail.empty?

        Outcome.new(success: true, message: "OTLP partial success (#{rejected} rejected spans)#{detail}")
      elsif status.in?(201..299)
        Outcome.new(success: true)
      else
        detail = body.try { |bytes| decode_status(bytes).try(&.message) }
        Outcome.new(retryable: Retry.retryable?(status), retry_after: Retry.after(status, headers),
          message: "OTLP export failed with HTTP #{status}#{diagnostic_detail(detail)}")
      end
    end

    private def diagnostic_detail(detail : String?) : String
      detail && !detail.empty? ? ": #{detail.scrub[0, 512]}" : ""
    end

    private def decode_response(bytes : Bytes) : Response?
      if @options.protocol.http_json?
        JsonDecoder.decode_response(IO::Memory.new(bytes))
      else
        io = IO::Memory.new(bytes)
        validate_protobuf(io, :response)
        Response.from_protobuf(io.rewind)
      end
    rescue
      nil
    end

    private def decode_status(bytes : Bytes) : Status?
      if @options.protocol.http_json?
        JsonDecoder.decode_status(IO::Memory.new(bytes))
      else
        io = IO::Memory.new(bytes)
        validate_protobuf(io, :status)
        Status.from_protobuf(io.rewind)
      end
    rescue
      nil
    end

    # The generated decoder allocates from wire lengths before checking EOF and
    # does not check every known field's wire type. Check the bounded wire
    # envelope before handing it to protobuf; RPC details stay opaque.
    private def validate_protobuf(io : IO::Memory, message : Symbol) : Nil
      while io.pos < io.size
        key = read_varint(io)
        tag = key >> 3
        wire = key & 7
        raise ArgumentError.new("Invalid protobuf field number") unless tag.in?(1_u64..0x1fff_ffff_u64)

        expected = expected_wire(message, tag)
        raise ArgumentError.new("Invalid protobuf wire type") if expected && wire != expected

        case wire
        when 0
          read_varint(io)
        when 1
          skip_bytes(io, 8_u64)
        when 2
          length = read_varint(io)
          start = io.pos
          skip_bytes(io, length)
          if message == :response && tag == 1
            validate_protobuf(IO::Memory.new(io.to_slice[start, length.to_i]), :partial)
          end
        when 5
          skip_bytes(io, 4_u64)
        else
          raise ArgumentError.new("Unsupported protobuf wire type")
        end
      end
    end

    private def expected_wire(message : Symbol, tag : UInt64) : Int32?
      case {message, tag}
      when {:response, 1}, {:partial, 2}, {:status, 2}, {:status, 3} then 2
      when {:partial, 1}, {:status, 1}                               then 0
      end
    end

    private def skip_bytes(io : IO::Memory, length : UInt64) : Nil
      raise IO::EOFError.new if length > io.size - io.pos

      io.pos += length.to_i
    end

    private def read_varint(io : IO::Memory) : UInt64
      value = 0_u64
      10.times do |index|
        byte = io.read_byte || raise IO::EOFError.new
        raise ArgumentError.new("Invalid protobuf varint") if index == 9 && byte > 1

        value |= (byte & 0x7f).to_u64 << (index * 7)
        return value if byte < 0x80
      end
      raise ArgumentError.new("Invalid protobuf varint")
    end
  end
end
