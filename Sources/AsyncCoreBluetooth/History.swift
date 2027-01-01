internal import AsyncEvents
import Synchronization

/// A reader that falls behind receives its buffered events before the overflow error.
public enum HistoryError: Error, Equatable {
  /// Choose a capacity of at least one item.
  case invalidCapacity
  /// This reader fell behind. Subscribe again to receive future events.
  case overflow
  /// The shared queue for advertisements filled before the manager could process them.
  case advertisementOverflow
}

extension Peripheral {
  /// Record the current phase and each subsequent phase across reconnects.
  ///
  /// Register before connecting to capture the first transition. The initial phase
  /// counts toward capacity. A slow reader drains its buffer before `HistoryError.overflow`.
  /// A system retry records both `.disconnected(reason)` and `.connecting` in order.
  /// For a connection you can send commands on, use `connectionState` or `connect`.
  public func connectionTransitions(capacity: Int = 64) -> AsyncThrowingStream<PeripheralConnectionPhase, any Error> {
    _connectionState.transitions(capacity: capacity)
  }

  /// A successful callback's originating session, even if processing it is delayed.
  public struct RSSIReading: Equatable, Sendable {
    /// The session that produced this sample, even if the device has since reconnected.
    public let session: Session
    /// Received signal strength in decibel-milliwatts.
    public let dBm: Int
  }

  /// Follow future successful readings across reconnects, including repeats.
  ///
  /// Ask for a new reading with `readRSSI()`. Use `rssi.current` for the cached
  /// value. Disconnecting clears the cache. Callback loss ends the stream with an error.
  public func rssiReadings(capacity: Int = 64) -> AsyncThrowingStream<RSSIReading, any Error> {
    signals.subscribe(capacity: capacity)
  }
}
