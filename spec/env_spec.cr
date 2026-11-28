require "./spec_helper"

describe SDK::Env do
  it "treats empty values as unset and parses booleans case-insensitively" do
    env = {"EMPTY" => "", "YES" => "TrUe", "NO" => "fALse", "INVALID" => "yes"}
    SDK::Env.string("ABSENT", env).should be_nil
    SDK::Env.string("EMPTY", env).should be_nil
    SDK::Env.boolean("EMPTY", env).should be_nil
    SDK::Env.boolean("YES", env).should be_true
    SDK::Env.boolean("NO", env).should be_false
    diagnostics = collect_diagnostics { SDK::Env.boolean("INVALID", env).should be_false }
    diagnostics.size.should eq(1)
    diagnostics.first[1].to_s.should contain(%q("yes"))
    diagnostics.first[2].should eq(Log::Severity::Warn)
  end

  it "parses non-negative Int32 values and preserves explicit zero timeouts" do
    env = {"ZERO" => "0", "DURATION" => "1500", "MAX" => "2147483647", "OVERFLOW" => "2147483648", "NEG" => "-1", "WRONG" => "1.5"}
    SDK::Env.integer("ZERO", env).should eq(0)
    SDK::Env.integer("MAX", env).should eq(Int32::MAX)
    SDK::Env.duration("DURATION", env).should eq(1500.milliseconds)
    SDK::Env.timeout("ZERO", env).should eq(0.seconds)
    SDK::Env.timeout("UNSET", env).should be_nil
    diagnostics = collect_diagnostics do
      {"OVERFLOW", "NEG", "WRONG"}.each { |name| SDK::Env.integer(name, env).should be_nil }
    end
    diagnostics.size.should eq(3)
    diagnostics.all?(&.[2].warn?).should be_true
  end

  it "resolves named values and deduplicates enumeration lists in order" do
    env = {"MODE" => "Http/JSON", "UNKNOWN" => "grpc", "LIST" => " B3, tracecontext , b3,,Baggage "}
    choices = {"http/json" => :json, "http/protobuf" => :protobuf}
    SDK::Env.enum("MODE", choices, env).should eq(:json)
    SDK::Env.list("LIST", env).should eq(["b3", "tracecontext", "baggage"])
    diagnostics = collect_diagnostics { SDK::Env.enum("UNKNOWN", choices, env).should be_nil }
    diagnostics.size.should eq(1)
    diagnostics.first[1].to_s.should contain("grpc")
  end
end
