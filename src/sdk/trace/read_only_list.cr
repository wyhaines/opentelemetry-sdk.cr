module OpenTelemetry::SDK::Trace
  # An indexable snapshot of a list. Elements retain their original types.
  # Concurrency: the list is immutable and can be shared when its elements can be shared.
  struct ReadOnlyList(T)
    include Indexable(T)

    @items : Array(T)?

    private def initialize(*, owned_items @items : Array(T)?)
    end

    # Copies the array so subsequent writes by the caller cannot change the snapshot.
    def initialize(items : Array(T))
      @items = items.dup unless items.empty?
    end

    def self.empty : ReadOnlyList(T)
      new(owned_items: nil)
    end

    # The SDK can transfer a finished span's array once every writer has stopped.
    protected def self.take_ownership(items : Array(T)) : ReadOnlyList(T)
      new(owned_items: items)
    end

    def size : Int32
      @items.try(&.size) || 0
    end

    # :nodoc:
    def unsafe_fetch(index : Int) : T
      items = @items || raise IndexError.new
      items.unsafe_fetch(index)
    end
  end
end
