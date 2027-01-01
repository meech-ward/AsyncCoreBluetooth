import CoreBluetooth

/// A single snapshot. A connected value belongs to the exact session sampled.
/// Restored connections become available after the central is powered on.
public enum PeripheralConnectionState: Equatable, Sendable, CustomStringConvertible {
  /// Also the initial state. A missing error alone cannot tell you whether anyone tried to connect.
  case disconnected(CBError?)
  /// A new attempt or a system reconnect is in progress.
  /// A system retry goes straight here. Use `connectionTransitions(capacity:)`
  /// to also record the preceding disconnect and its reason.
  case connecting
  /// Core Bluetooth has restored the link. Wait for readiness before issuing commands.
  case restoring
  /// Use the associated connection for commands. A disconnect can still interrupt them.
  case connected(Peripheral.Connection)
  /// Wait for the disconnect to complete before reconnecting.
  case disconnecting
  /// The attempt failed with a Core Bluetooth error.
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

  /// Read the connection state without starting a task or opening another subscription.
  ///
  /// Keep the device alive while observing it. The reader holds a weak reference.
  /// A connection returned in a `.connected` state keeps its device alive.
  public struct ConnectionStates: Sendable {
    private weak let peripheral: Peripheral?
    private let link: BluetoothState<Link>

    fileprivate init(_ peripheral: Peripheral) {
      self.peripheral = peripheral
      link = peripheral.link
    }

    /// Read the state once from any actor.
    public var current: PeripheralConnectionState { .init(link.current, on: peripheral) }

    /// Read the state on the main actor and track changes in an Observation scope.
    @MainActor public var tracked: PeripheralConnectionState { .init(link.tracked, on: peripheral) }

    /// Sample the state on the first pull, then follow the latest updates.
    /// Brief transitions can be skipped. Use `connectionTransitions(capacity:)` to record phases.
    public var latestValues: some AsyncSequence<PeripheralConnectionState, Never> & Sendable {
      link.latestValues.map { [weak peripheral] snapshot in
        PeripheralConnectionState(snapshot, on: peripheral)
      }
    }
  }
}
