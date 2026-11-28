require "./spec_helper"

describe OpenTelemetry::Context::Key do
  it "can return a unique key" do
    key = OpenTelemetry::Context::Key.new("key")
    key.name.should eq "key"
  end

  it "two keys with the same name should not be logically equivalent" do
    key1 = OpenTelemetry::Context::Key.new("key")
    key2 = OpenTelemetry::Context::Key.new("key")
    key1.name.should eq "key"
    key2.name.should eq "key"
    key1.should_not eq key2
  end

  it "two keys with the same name and id are logically equivalaent" do
    id = CSUUID.unique
    key1 = OpenTelemetry::Context::Key.new(name: "key", id: id)
    key2 = OpenTelemetry::Context::Key.new(name: "key", id: id)
    key1.name.should eq "key"
    key2.name.should eq "key"
    key1.id.should eq key2.id
    key1.should eq key2
  end
end

describe OpenTelemetry::Context do
  it "should have a usable base context" do
    OpenTelemetry::Context["foo"] = "bar"
    OpenTelemetry::Context["foo"].should eq "bar"
    OpenTelemetry::Context::Key.new("foo").value.should eq "bar"
  end

  it "should allow an imperative attach and detach of a context" do
    entries = SplayTreeMap(String, String).new
    entries["foo"] = "bar"
    entries["bar"] = "baz"
    previous = OpenTelemetry::Context.current
    token = OpenTelemetry::Context.attach(entries)
    OpenTelemetry::Context["foo"].should eq "bar"
    OpenTelemetry::Context["bar"].should eq "baz"
    OpenTelemetry::Context.detach(token).should be_true
    OpenTelemetry::Context.current.object_id.should eq previous.object_id
  end

  it "should allow an implicit attach and detach of a context" do
    entries = SplayTreeMap(String, String).new
    entries["foo"] = "bar"
    entries["bif"] = "baz"
    OpenTelemetry::Context.with(entries) do
      OpenTelemetry::Context["foo"].should eq "bar"
      OpenTelemetry::Context["bif"].should eq "baz"
    end
  end

  it "should allow attachment of a new context for the duration of a block" do
    OpenTelemetry::Context["one"] = "1"
    OpenTelemetry::Context["two"] = "2"
    OpenTelemetry::Context.with({"three" => "3"}) do
      OpenTelemetry::Context["one"].should eq "1"
      OpenTelemetry::Context["two"].should eq "2"
      OpenTelemetry::Context["three"].should eq "3"
    end
    OpenTelemetry::Context["one"].should eq "1"
    OpenTelemetry::Context["two"].should eq "2"
    OpenTelemetry::Context["three"]?.should be_nil
  end

  it "pops the top context even when the detach token does not match" do
    OpenTelemetry::Context.clear
    parent = OpenTelemetry::Context.new
    parent_token = OpenTelemetry::Context.attach(parent)
    child_token = OpenTelemetry::Context.attach({"child" => "value"})

    parent_token.should eq parent.object_id
    OpenTelemetry::Context.detach(parent_token).should be_false
    OpenTelemetry::Context.current.object_id.should eq parent.object_id
    OpenTelemetry::Context.detach(parent_token).should be_true
    OpenTelemetry::Context.detach(child_token).should be_false
    OpenTelemetry::Context.stack.should be_empty
  ensure
    OpenTelemetry::Context.clear
  end

  it "attaches a context or entries for a block and returns its result" do
    previous = OpenTelemetry::Context.current
    context = OpenTelemetry::Context.new({"attached" => "context"})
    result = OpenTelemetry::Context.attach(context) do |ctx|
      ctx.object_id.should eq context.object_id
      OpenTelemetry::Context.current.object_id.should eq ctx.object_id
      nested_result = OpenTelemetry::Context.attach({:attached => 42}) do |nested|
        OpenTelemetry::Context.current.object_id.should eq nested.object_id
        nested["attached"].should eq "42"
        :nested_result
      end
      nested_result.should eq :nested_result
      OpenTelemetry::Context.current.object_id.should eq ctx.object_id
      :result
    end

    result.should eq :result
    OpenTelemetry::Context.current.object_id.should eq previous.object_id
  end

  it "restores the previous context when with(context) raises" do
    previous = OpenTelemetry::Context.current
    context = OpenTelemetry::Context.new
    result = OpenTelemetry::Context.with(context) do |ctx|
      ctx.object_id.should eq context.object_id
      OpenTelemetry::Context.current.object_id.should eq context.object_id
      :result
    end
    result.should eq :result
    OpenTelemetry::Context.current.object_id.should eq previous.object_id

    expect_raises(ArgumentError, "block failed") do
      OpenTelemetry::Context.with(context) do
        raise ArgumentError.new("block failed")
      end
    end
    OpenTelemetry::Context.current.object_id.should eq previous.object_id
  end

  it "merges entries into a copy and yields the original values" do
    parent = OpenTelemetry::Context.new({"keep" => "old", "override" => "old"})
    values = {:override => 2, :added => 3}
    OpenTelemetry::Context.with(parent) do
      result = OpenTelemetry::Context.with(values) do |ctx, yielded_values|
        yielded_values.should eq values
        ctx.object_id.should_not eq parent.object_id
        OpenTelemetry::Context.current.object_id.should eq ctx.object_id
        ctx["keep"].should eq "old"
        ctx["override"].should eq "2"
        ctx["added"].should eq "3"
        OpenTelemetry::Context["keep"] = "changed in child"
        :merged
      end

      result.should eq :merged
      OpenTelemetry::Context.current.object_id.should eq parent.object_id
      parent["keep"].should eq "old"
      parent["override"].should eq "old"
      parent["added"]?.should be_nil
    end
  end

  it "sets an entry in a copy and yields the original value" do
    parent = OpenTelemetry::Context.new({"key" => "old", "keep" => "old"})
    OpenTelemetry::Context.with(parent) do
      result = OpenTelemetry::Context.with(:key, 42) do |ctx, value|
        value.should eq 42
        ctx.object_id.should_not eq parent.object_id
        OpenTelemetry::Context.current.object_id.should eq ctx.object_id
        ctx["keep"].should eq "old"
        ctx["key"].should eq "42"
        :set
      end

      result.should eq :set
      OpenTelemetry::Context.current.object_id.should eq parent.object_id
      parent["key"].should eq "old"
    end
  end

  it "stores a Key under its name so Key#get finds the value" do
    key = OpenTelemetry::Context.create_key("request.id")
    OpenTelemetry::Context.with(key, "abc") do |ctx|
      key.get(ctx).should eq "abc"
      key.get.should eq "abc"
    end
    OpenTelemetry::Context.with({key => "def"}) do |ctx|
      key.get(ctx).should eq "def"
    end
  end

  it "context is per-fiber" do
    fiber_a_context_stack_id = nil
    fiber_b_context_stack_id = nil
    fiber_a_context_id = nil
    fiber_b_context_id = nil

    finished = Channel(Bool).new

    spawn(name: "Fiber A") do
      fiber_a_context_stack_id = OpenTelemetry::Context.stack.object_id
      fiber_a_context_id = OpenTelemetry::Context.current.object_id
      finished.send(true)
    end

    spawn(name: "Fiber B") do
      fiber_b_context_stack_id = OpenTelemetry::Context.stack.object_id
      fiber_b_context_id = OpenTelemetry::Context.current.object_id
      finished.send(true)
    end

    finished.receive
    finished.receive

    fiber_a_context_stack_id.should_not eq fiber_b_context_stack_id
    fiber_a_context_id.should_not eq fiber_b_context_id
    fiber_b_context_stack_id.should_not eq fiber_a_context_stack_id
    fiber_b_context_id.should_not eq fiber_a_context_id
  end

  it "creates distinct unnamed keys and compares keys by their IDs" do
    first = OpenTelemetry::Context.create_key
    second = OpenTelemetry::Context.create_key
    same_id = OpenTelemetry::Context::Key.new(name: "different name", id: first.id)

    first.name.should_not be_empty
    first.name.should_not eq second.name
    (first <=> same_id).should eq 0
    (first <=> second).should eq(first.id <=> second.id)
  end

  it "reads and writes values through the current and explicit context aliases" do
    context = OpenTelemetry::Context.new
    key = OpenTelemetry::Context.attach(context) { OpenTelemetry::Context.create_key }
    missing = OpenTelemetry::Context.create_key("missing")

    OpenTelemetry::Context.with(context) do
      OpenTelemetry::Context.set_value(key, "attached")
      OpenTelemetry::Context.value(key).should eq "attached"
      OpenTelemetry::Context.value?(key).should eq "attached"
      OpenTelemetry::Context.value?(missing).should be_nil
      key.get.should eq "attached"
      expect_raises(KeyError) { OpenTelemetry::Context.value(missing) }
    end

    context.set_value(key, "explicit")
    context.value(key).should eq "explicit"
    context.value?(key).should eq "explicit"
    context.value?(missing).should be_nil
    key.get(context).should eq "explicit"
    expect_raises(KeyError) { context.value(missing) }
  end
end
