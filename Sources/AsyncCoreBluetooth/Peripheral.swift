internal import AsyncEvents
internal import AsyncObservable
import CoreBluetooth
import DequeModule
import Foundation

/// The possible states of a peripheral connection.
///
/// The connection state transitions typically follow these patterns:
/// - Normal connection: `.disconnected` → `.connecting` → `.connected`
/// - Normal disconnection: `.connected` → `.disconnecting` → `.disconnected`
/// - Failed connection: `.disconnected` → `.connecting` → `.failedToConnect`
/// - Unexpected disconnection: `.connected` → `.disconnected(error)`
/// - System retry: `.connected` → `.disconnected(reason)` → `.connecting`
///
/// Use connectionTransitions(capacity:) for ordered phases and connectionState for the usable connection.
public enum PeripheralConnectionPhase: Equatable, Sendable {
  /// The link is down. This is also the initial phase.
  case disconnected(CBError?)
  /// A connection attempt or a system reconnect is in progress.
  case connecting
  /// The radio reported a link. Use `connectionState` to obtain a session for commands.
  case connected
  /// The manager requested a disconnect and is waiting for it to finish.
  case disconnecting
  /// An attempt failed before the link was established.
  case failedToConnect(CBError)

  /// Returns a string representation of the connection state.
  /// - Returns: A human-readable string describing the current state.
  public var description: String {
    switch self {
    case .disconnected(let error):
      return "Disconnected" + (error.map { ": \($0.localizedDescription)" } ?? "")
    case .connecting:
      return "Connecting"
    case .connected:
      return "Connected"
    case .disconnecting:
      return "Disconnecting"
    case .failedToConnect(let error):
      return "Failed to connect: \(error.localizedDescription)"
    }
  }
}

/// A remote peripheral discovered or retrieved by a central manager.
///
/// Keep the manager alive while using its peripherals. Releasing it closes
/// admission immediately, even before the radio actor runs cleanup.
///
/// Connect before issuing commands. The peripheral serializes operations sharing
/// a callback and an attribute. Cancelling a task immediately releases its wait.
/// An operation already sent to the device can still take effect. Its callback
/// is consumed before the next matching operation starts.
///
/// Disconnecting ends the session and fails all outstanding operations. Discover
/// fresh services and characteristics after reconnecting, even on the same device.
/// The delegate can buffer 4,096 callbacks. If it fills, the session ends with
/// `PeripheralOperationError.callbackOverflow` and must be reconnected.
///
/// Equality compares identifiers only. An expired handle equals a fresh one for the same device.
@BluetoothActor public final class Peripheral: Identifiable, Hashable {
  /// The device identifier used to retrieve this peripheral again.
  public nonisolated let identifier: UUID

  public nonisolated static func == (lhs: Peripheral, rhs: Peripheral) -> Bool {
    lhs.identifier == rhs.identifier
  }

  public nonisolated func hash(into hasher: inout Hasher) {
    hasher.combine(identifier)
  }

  /// The most recent name reported by the peripheral.
  public nonisolated let name: BluetoothState<String?>
  let _name: Writer<String?>

  /// The connection state, including connection failures and disconnect errors.
  nonisolated let link: BluetoothState<Link>
  let _connectionState: LinkStorage
  // What this manager submitted. A restored or externally initiated link has
  // no known configuration. A system reconnect continues the same request.
  var requestedOptions: ConnectionOptions?
  var notificationGroups: [NotificationPath: NotificationGroup] = [:]

  /// All discovered service instances. Nil before discovery or after disconnect.
  public nonisolated let services: BluetoothState<[Service]?>
  let _services = ResettingWriter<[Service]?>(nil) { $0 != nil }

  /// Successful signal strength readings, in dBm.
  public nonisolated let rssi: BluetoothState<Int?>
  let signals = EventSource<RSSIReading>(overflow: HistoryError.overflow, invalidCapacity: HistoryError.invalidCapacity)
  let _rssi = Writer<Int?>(nil)

  package let cbPeripheral: CBPeripheral
  package var delegate: CBPeripheralDelegate?

  var peripheralDelegate: PeripheralDelegate?
  var callbackSequence: UInt64 = 0
  var deferredStarts: [() -> Void] = []
  var ambiguousReads: Set<ObjectIdentifier> = []
  private(set) var overflowed = false

  let retiredServices = NSHashTable<CBService>.weakObjects()
  var knownServices: [ObjectIdentifier: Service.Publication] = [:]
  var knownCharacteristics: [ObjectIdentifier: Characteristic.Publication] = [:]
  var includedAndDescriptors = IncludedAndDescriptors()

  var cancellations: [OperationID: () -> Void] = [:]
  let serviceDiscoveries = PeripheralOperationQueue<[Service]>()
  let characteristicDiscoveries = PeripheralOperationQueue<[Characteristic]>()
  let reads = PeripheralOperationQueue<Data>()
  let rssiReads = PeripheralOperationQueue<Int>()
  let writes = PeripheralOperationQueue<Void>()
  let notificationChanges = PeripheralOperationQueue<Bool>()
  let channelRequests = PeripheralOperationQueue<L2CAPChannel>()
  var openingPSM: CBL2CAPPSM?
  var pendingWrites: Deque<PendingWrite> = []

  private weak var owner: CentralManager?

  init(cbPeripheral: CBPeripheral, owner: CentralManager) {
    self.owner = owner
    _name = Writer(cbPeripheral.name)
    self.name = BluetoothState(_name.feed)
    self.services = BluetoothState(_services.feed)
    self.rssi = BluetoothState(_rssi.feed)
    self.cbPeripheral = cbPeripheral
    identifier = cbPeripheral.identifier
    let state: PeripheralConnectionPhase =
      switch cbPeripheral.state {
      case .connected: .connected
      case .connecting: .connecting
      case .disconnecting: .disconnecting
      case .disconnected: .disconnected(nil)
      @unknown default: .disconnected(nil)
      }
    let initial = state == .connected ? PeripheralDelegate(for: cbPeripheral, owner: owner) : nil
    let connection = LinkStorage(
      state,
      session: initial.map { Session(id: $0.session) },
      restoring: owner.bleState.current != .poweredOn
    )
    link = BluetoothState(connection.feed)
    _connectionState = connection
    if let adapter = initial {
      peripheralDelegate = adapter
      adapter.start(on: self)
      cbPeripheral.delegate = adapter
    }
  }

  func setConnectionState(_ state: PeripheralConnectionPhase, reconnecting: Bool = false) {
    var disconnectError: (any Error)?
    switch state {
    case .disconnected(let reason):
      disconnectError = Self.packetError(
        reason: reason,
        requested: link.current.phase == .disconnecting,
        reconnecting: reconnecting
      )
      finishDisconnectedSession(packetError: disconnectError)
      if !reconnecting { requestedOptions = nil }
    case .failedToConnect(let error):
      finishDisconnectedSession(packetError: error)
      requestedOptions = nil
    case .connected:
      if peripheralDelegate == nil && !overflowed, let owner {
        let adapter = PeripheralDelegate(for: cbPeripheral, owner: owner)
        peripheralDelegate = adapter
        adapter.start(on: self)
        cbPeripheral.delegate = adapter
        _name.send(cbPeripheral.name)
      }
    case .connecting, .disconnecting:
      break
    }
    _connectionState.update(
      state,
      session: peripheralDelegate.map { Session(id: $0.session) },
      restoring: owner?.bleState.current != .poweredOn,
      reconnecting: reconnecting
    )
    notificationsChangedConnection(disconnectError: disconnectError)
  }

  // A nil callback error alone is insufficient evidence of a clean local stop.
  static func packetError(reason: CBError?, requested: Bool, reconnecting: Bool) -> (any Error)? {
    if let reason { return reason }
    if requested && !reconnecting { return nil }
    return PeripheralConnectionError.disconnectedWhileWorking
  }

  // This can run before a local cancellation finishes if the OS is reconnecting.
  func finishDisconnectedSession(packetError: (any Error)?) {
    flushCallbacks(stopping: true)
    for group in notificationGroups.values {
      group.rejectPending(PeripheralConnectionError.disconnectedWhileWorking, on: self)
    }
    endSession(error: PeripheralConnectionError.disconnectedWhileWorking, packetError: packetError)
    overflowed = false
  }

  func callbackOverflow(session: UUID) {
    guard peripheralDelegate?.session == session else { return }
    overflowed = true
    _connectionState.retireSession()
    endNotifications(PeripheralOperationError.callbackOverflow)
    signals.failSubscribers(throwing: PeripheralOperationError.callbackOverflow)
    let error = PeripheralOperationError.callbackOverflow
    endSession(error: error, packetError: error)
  }

  private func endSession(error: Error, packetError: Error?) {
    if let peripheralDelegate, cbPeripheral.delegate === peripheralDelegate {
      cbPeripheral.delegate = nil
    }
    peripheralDelegate = nil
    callbackSequence = 0
    serviceDiscoveries.fail(for: ObjectIdentifier(self), error: error)
    rssiReads.fail(for: ObjectIdentifier(self), error: error)
    invalidateServices(knownServices.values.map(\.handle.service), error: error, packetError: packetError)
    retiredServices.removeAllObjects()
    _services.send(nil)
    _rssi.send(nil)
    channelRequests.fail(for: ObjectIdentifier(self), error: error)
    openingPSM = nil
  }

  func requireConnected() throws {
    try Task.checkCancellation()
    flushCallbacks()
    guard !overflowed else { throw PeripheralOperationError.callbackOverflow }
    guard _connectionState.current == .connected, peripheralDelegate?.canIssueCommands == true else {
      throw PeripheralOperationError.notConnected
    }
  }
}

@BluetoothActor
extension Peripheral.Connection {
  /// Reads the current received signal strength in dBm. A failed request
  /// preserves the previous successful reading and throws the native error.
  @discardableResult
  public func readRSSI() async throws -> Int {
    try validateSession()
    return try await perform(peripheral.rssiReads, for: peripheral) { $0.cbPeripheral.readRSSI() }
  }

  /// Reads a characteristic and publishes the result to its observers.
  ///
  /// Core Bluetooth uses the same callback for reads and notifications.
  /// While notifications are on, this throws `PeripheralOperationError.readWhileNotifying`.
  /// While an attached subscription recovers after a service change or system reconnect,
  /// a competing read throws `PeripheralOperationError.notificationChangeInProgress`.
  /// For the next update, register a packet reader before enabling notifications.
  @discardableResult
  public func readValue(for characteristic: Characteristic) async throws -> Data {
    try validate(characteristic)
    let raw = characteristic.characteristic
    guard !peripheral.notificationChanges.hasPending(for: raw) else {
      throw PeripheralOperationError.notificationChangeInProgress
    }
    guard !characteristic.notifying else { throw PeripheralOperationError.readWhileNotifying }
    guard !peripheral.ambiguousReads.contains(ObjectIdentifier(raw)) else {
      throw PeripheralOperationError.ambiguousRead
    }
    guard characteristic.properties.contains(.read) else { throw PeripheralOperationError.unsupportedProperty }
    guard !isRecoveringNotifications(for: characteristic) else {
      throw PeripheralOperationError.notificationChangeInProgress
    }
    return try await perform(peripheral.reads, for: raw) { $0.cbPeripheral.readValue(for: raw) }
  }

  private func isRecoveringNotifications(for characteristic: Characteristic) -> Bool {
    guard let service = characteristic.service else { return false }
    let path = NotificationPath(service: service.uuid, field: characteristic.uuid)
    return peripheral.notificationGroups[path]?.isRecovering(service, in: peripheral.services.current ?? []) == true
  }

  /// Enables or disables notifications or indications.
  ///
  /// A validated match normally needs no device request. If a change failed
  /// while the switch still reported on, an explicit enable asks Core Bluetooth
  /// again. There is no automatic retry. For a submitted request the callback must
  /// report the requested state without an error. A mismatch throws
  /// ``Peripheral/NotificationError/enableRejected`` or ``Peripheral/NotificationError/disableRejected``.
  ///
  /// The state can change again before the caller resumes. An error or cancellation
  /// can leave notifications enabled. Read ``Characteristic/isNotifying`` for the latest state.
  /// A pending subscription change must finish first. A pending read blocks a change.
  /// A managed loop that enabled this switch owns it through asynchronous cleanup.
  /// While the loop recovers its unique path, manual changes throw
  /// `Peripheral.NotificationError.managedByReader`.
  /// You can still stop a switch that was already on at discovery.
  public func setNotifyValue(_ enabled: Bool, for characteristic: Characteristic) async throws {
    let observed = try await changeNotifications(enabled, for: characteristic, owner: nil)
    guard observed == enabled else {
      throw enabled ? Peripheral.NotificationError.enableRejected : Peripheral.NotificationError.disableRejected
    }
  }

  func changeNotifications(
    _ enabled: Bool,
    for characteristic: Characteristic,
    owner: NotificationGroup?
  ) async throws -> Bool {
    try validate(characteristic)
    if !characteristic.inheritedNotifications {
      guard characteristic.notificationGroup === owner, owner != nil || !isRecoveringNotifications(for: characteristic)
      else { throw Peripheral.NotificationError.managedByReader }
    }
    let raw = characteristic.characteristic
    guard !peripheral.notificationChanges.hasPending(for: raw) else {
      throw PeripheralOperationError.notificationChangeInProgress
    }
    if characteristic.notifying == enabled && characteristic.notificationFailure == nil { return enabled }
    guard !peripheral.reads.hasPending(for: raw) else { throw PeripheralOperationError.readInProgress }
    guard
      !characteristic.properties.isDisjoint(with: [
        .notify, .indicate, .notifyEncryptionRequired, .indicateEncryptionRequired,
      ])
    else {
      throw PeripheralOperationError.unsupportedProperty
    }
    return try await perform(peripheral.notificationChanges, for: raw) {
      characteristic.requestedNotifications = enabled
      $0.cbPeripheral.setNotifyValue(enabled, for: raw)
    }
  }
}
