class OpenTelemetry::Exporter::OTLP
  private struct Outcome
    getter? success : Bool
    getter? retryable : Bool
    getter? stale_connection : Bool
    getter retry_after : Time::Span?
    getter message : String?
    getter exception : Exception?

    def initialize(@success = false, @retryable = false, @retry_after = nil, @message = nil, @exception = nil,
                   @stale_connection = false)
    end
  end

  private module Retry
    def self.retryable?(status : Int32) : Bool
      status.in?(429, 502, 503, 504)
    end

    def self.retryable?(error : Exception) : Bool
      return true if error.is_a?(IO::Error)
      {% unless flag?(:without_openssl) %}
        if error.is_a?(OpenSSL::SSL::Error)
          return error.underlying_eof? || error.error.syscall?
        end
      {% end %}
      false
    end

    def self.after(status : Int32, headers : HTTP::Headers) : Time::Span?
      return unless status.in?(429, 503) && (value = headers["Retry-After"]?)
      value = value.strip(" \t")
      if value.matches?(/\A[0-9]+\z/)
        (value.to_i64? || Int64::MAX).seconds
      elsif time = HTTP.parse_time(value)
        Math.max(time - Time.utc, Time::Span.zero)
      end
    end

    def self.backoff(ceiling : Time::Span) : Time::Span
      ms = ceiling.total_milliseconds.to_i
      rand((ms // 2)..ms).milliseconds
    end
  end
end
