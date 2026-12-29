internal import AsyncObservable

/// Read the latest value once, track it in a view or follow updates in a loop.
public struct BluetoothState<Value: Sendable>: Sendable {
  private let feed: Feed<Value>

  init(_ feed: Feed<Value>) { self.feed = feed }

  /// Read once from any actor, without registering for Observation.
  public var current: Value { feed.current }

  /// Read now on MainActor and track changes in the current Observation scope.
  @MainActor public var tracked: Value { feed.tracked }

  /// Read current state on the first pull, then the latest. Intermediate values can be skipped.
  public var latestValues: Values { Values(base: feed.latestValues) }

  /// Each iterator starts with the value current at its first pull. Intermediate changes can be skipped.
  public struct Values: Sendable, AsyncSequence {
    fileprivate let base: Feed<Value>.Values

    public func makeAsyncIterator() -> Iterator { Iterator(base: base.makeAsyncIterator()) }

    /// One reader of the latest state. Give each consuming task its own iterator.
    public struct Iterator: AsyncIteratorProtocol {
      fileprivate var base: Feed<Value>.Values.Iterator

      public mutating func next(isolation actor: isolated (any Actor)? = #isolation) async -> Value? {
        await base.next(isolation: actor)
      }
    }
  }
}
