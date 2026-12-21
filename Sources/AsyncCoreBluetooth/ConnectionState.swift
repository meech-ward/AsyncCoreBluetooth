import CoreBluetooth

/// A single snapshot. A connected value belongs to the exact session sampled.
/// Restored connections become available after the central is powered on.
public enum PeripheralConnectionState: Equatable, Sendable, CustomStringConvertible {
  case disconnected(CBError?)
  case connecting
  /// Core Bluetooth has restored the link. Wait for readiness before issuing commands.
  case restoring
  case connected(Peripheral.Connection)
  case disconnecting
  case failedToConnect(CBError)
  /// The radio reported connected but this session can no longer accept work.
  /// Disconnect before retrying. If the peripheral was released, retrieve it again.
  case unavailable

  fileprivate init(_ link: Peripheral.Link, on peripheral: Peripheral?) {
    switch link.phase {
    case .disconnected(let error): self = .disconnected(error)
    case .connecting: self = .connecting
    case .connected where link.isRestoring: self = .restoring
    case .connected:
      guard let session = link.session, let peripheral else {
        self = .unavailable
        return
      }
      self = .connected(.init(peripheral, session: session))
    case .disconnecting: self = .disconnecting
    case .failedToConnect(let error): self = .failedToConnect(error)
    }
  }

  public var description: String {
    switch self {
    case .disconnected(let error): PeripheralConnectionPhase.disconnected(error).description
    case .connecting: "Connecting"
    case .restoring: "Restoring"
    case .connected: "Connected"
    case .disconnecting: "Disconnecting"
    case .failedToConnect(let error): PeripheralConnectionPhase.failedToConnect(error).description
    case .unavailable: "Connection unavailable"
    }
  }
}

extension Peripheral {
  /// Use this for a first read or to follow the latest usable session across reconnects.
  public nonisolated var connectionState: ConnectionStates { ConnectionStates(self) }

  /// The reader retains the feed, never the device. Only a returned connection holds
  /// the device. Projecting an existing snapshot creates no task or second subscription.
  public struct ConnectionStates: Sendable {
    private weak let peripheral: Peripheral?
    private let link: BluetoothState<Link>

    fileprivate init(_ peripheral: Peripheral) {
      self.peripheral = peripheral
      link = peripheral.link
    }

    public var current: PeripheralConnectionState { .init(link.current, on: peripheral) }

    @MainActor public var tracked: PeripheralConnectionState { .init(link.tracked, on: peripheral) }

    /// First the latest state, then updates. A slow reader may observe A followed
    /// directly by B. Use connectionTransitions(capacity:) to record every phase.
    public var latestValues: some AsyncSequence<PeripheralConnectionState, Never> & Sendable {
      link.latestValues.map { [weak peripheral] snapshot in
        PeripheralConnectionState(snapshot, on: peripheral)
      }
    }
  }
}
