internal import AsyncObservable

/// One reading. Choose a snapshot, an Observation dependency or a sequence of latest values.
public struct BluetoothState<Value: Sendable>: Sendable {
  private let feed: Feed<Value>

  init(_ feed: Feed<Value>) { self.feed = feed }

  /// Read once from any actor, without registering for Observation.
  public var current: Value { feed.current }

  /// Read now on MainActor and track changes in the current Observation scope.
  @MainActor public var tracked: Value { feed.tracked }

  /// Read current state on the first pull, then the latest. Intermediate values can be skipped.
  public var latestValues: Values { Values(base: feed.latestValues) }

  public struct Values: Sendable, AsyncSequence {
    fileprivate let base: Feed<Value>.Values

    public func makeAsyncIterator() -> Iterator { Iterator(base: base.makeAsyncIterator()) }

    public struct Iterator: AsyncIteratorProtocol {
      fileprivate var base: Feed<Value>.Values.Iterator

      public mutating func next(isolation actor: isolated (any Actor)? = #isolation) async -> Value? {
        await base.next(isolation: actor)
      }
    }
  }
}
