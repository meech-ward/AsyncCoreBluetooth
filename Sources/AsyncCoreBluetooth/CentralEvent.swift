import CoreBluetooth
import Foundation

/// A snapshot of the central manager's restored state. The peripherals remain live handles.
public struct CentralRestoredState: Sendable {
  /// Devices the system returned to the app at launch.
  public let peripherals: [Peripheral]
  /// Service filters supplied with the restored scan, if available. Check `isScanning` separately.
  public let scanServices: [BluetoothUUID]?
  /// Whether the scan requested repeated discoveries. The system controls delivery.
  public let allowDuplicates: Bool
  /// The restored filter for service solicitation, when present.
  public let solicitedServiceUUIDs: [BluetoothUUID]?
  /// Whether Core Bluetooth reported an active scan when it delivered the snapshot.
  public let isScanning: Bool
}

/// A callback delivered to a central manager. Subscribe with ``CentralManager/events(capacity:)``.
public enum CentralEvent: Sendable {
  /// The manager reported a new availability state. Wait for `.poweredOn` before scanning.
  case stateChanged(CBManagerState)
  /// The manager received preserved state. Read `restoredState.current` if you subscribed later.
  case restored(CentralRestoredState)
  /// Signal strength in dBm, or nil when Core Bluetooth supplied 127.
  /// Contains the recognized advertisement fields. The optional interop delegate receives all keys.
  case discovered(peripheral: Peripheral, advertisementData: [AdvertisementDataValue], rssi: Int?)
  /// This manager established a link. Read `connectionState` to obtain the current connection.
  case connected(Peripheral)
  /// The attempt ended before a connection was available.
  case failedToConnect(peripheral: Peripheral, error: CBError)
  /// This manager uses the timestamped Core Bluetooth callback. The flag
  /// reflects whether this manager is reconnecting. Explicit cancellation takes
  /// precedence over a simultaneous system reconnect. In that case the managed
  /// event reports the final disconnect or failure. The forwarding delegate
  /// receives each native callback. A normal reconnect invalidates the old
  /// session before the peripheral enters `.connecting`.
  case disconnected(peripheral: Peripheral, timestamp: CFAbsoluteTime?, isReconnecting: Bool, error: CBError?)
  #if !os(macOS)
    /// A system connection event, independent of this app's local connection.
    case connection(CBConnectionEvent, peripheral: Peripheral)
    /// Authorization is absent on platforms that don't expose ANCS.
    case ancsAuthorizationChanged(peripheral: Peripheral, authorized: Bool?)
  #endif
}
