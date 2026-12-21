internal import AsyncEvents
import Synchronization

/// A reader drains its accepted prefix before an overflow is reported.
/// The initial sample counts toward capacity.
public enum HistoryError: Error, Equatable {
  case invalidCapacity
  case overflow
  case advertisementOverflow
}

extension Peripheral {
  /// First the current phase, then published phases across reconnects.
  /// The replay counts toward capacity. A phase does not identify a session.
  /// Register before requesting a command. This trace cannot grant a session.
  /// On overflow the accepted prefix is followed by HistoryError.overflow.
  public func connectionTransitions(capacity: Int = 64) -> AsyncThrowingStream<PeripheralConnectionPhase, any Error> {
    _connectionState.transitions(capacity: capacity)
  }

  /// A successful callback's originating session, even if processing it is delayed.
  public struct RSSIReading: Equatable, Sendable {
    public let session: Session
    public let dBm: Int
  }

  /// Future successful readings only, including equal samples. Use rssi.current
  /// for a previously cached reading. Disconnect clears the cache. This trace
  /// follows the device across reconnects. Callback loss ends it with an error.
  public func rssiReadings(capacity: Int = 64) -> AsyncThrowingStream<RSSIReading, any Error> {
    signals.subscribe(capacity: capacity)
  }
}
