internal import AsyncObservable

/// The owner is an actor with a nonisolated deinit. Its stored properties
/// still release independently. This one publishes a terminal reset when
/// needed, then lets the writer finish any retained read handles.
struct ResettingWriter<Value: Sendable>: ~Copyable {
  private let source: Writer<Value>
  private let initial: Value
  private let needsReset: @Sendable (Value) -> Bool

  init(_ initial: Value, needsReset: @escaping @Sendable (Value) -> Bool) {
    self.initial = initial
    self.needsReset = needsReset
    source = Writer(initial)
  }

  var feed: Feed<Value> { source.feed }
  func send(_ value: Value) { source.send(value) }
  deinit {
    if needsReset(feed.current) { source.send(initial) }
  }
}
