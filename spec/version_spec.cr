require "./spec_helper"
require "yaml"

describe "SDK version" do
  it "uses the version in shard.yml" do
    manifest = YAML.parse(File.read(File.join(__DIR__, "../shard.yml")))
    SDK::VERSION.should eq(manifest["version"].as_s)
  end
end
