import AsyncObservable
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import DequeModule
import Foundation

/// A device's local connection to a central manager.
///
/// Observe ``Peripheral/connectionState`` to distinguish a failed attempt
/// from a connection that ended after the device was ready.
public enum PeripheralConnectionState: Equatable, Sendable {
  /// No active connection. The error is nil initially and may be nil after a disconnect.
  case disconnected(CBError?)
  /// The manager has requested a connection.
  case connecting
  /// The device is ready for service discovery.
  case connected
  /// The manager has requested cancellation of an attempt or an active connection.
  case disconnecting
  /// The attempt failed. Inspect the associated error before retrying.
  case failedToConnect(CBError)

  /// A short label that includes the error's localized description when available.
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
/// Connect before issuing commands. The peripheral serializes operations sharing
/// a callback and an attribute. Cancelling a task immediately releases its wait.
/// An operation already sent to the device can still take effect. Its callback
/// is consumed before the next matching operation starts.
///
/// Disconnecting ends the session and fails all outstanding operations. Discover
/// fresh services and characteristics after reconnecting, even on the same device.
/// The delegate can buffer 4,096 callbacks. If it fills, the session ends with
/// `PeripheralOperationError.callbackOverflow` and must be reconnected.
public actor Peripheral: Identifiable, Hashable {
  /// The device identifier used to retrieve this peripheral again.
  @MainActor
  public let identifier: UUID

  public static func == (lhs: Peripheral, rhs: Peripheral) -> Bool {
    lhs.identifier == rhs.identifier
  }

  public static func != (lhs: Peripheral, rhs: Peripheral) -> Bool {
    lhs.identifier != rhs.identifier
  }

  public nonisolated func hash(into hasher: inout Hasher) {
    hasher.combine(identifier)
  }

  // Commands and callbacks share the central manager's serial queue.
  private nonisolated let executor: BluetoothExecutor
  /// The serial executor shared with the manager that owns this peripheral.
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    executor.asUnownedSerialExecutor()
  }

  /// The most recent name reported by the peripheral.
  @MainActor
  public var name: some AsyncObservableReadOnly<String?> { _name }
  let _name: BluetoothState<String?>

  /// The connection state, including connection failures and disconnect errors.
  @MainActor
  public var connectionState: some AsyncObservableReadOnly<PeripheralConnectionState> { _connectionState }
  nonisolated let _connectionState: BluetoothState<PeripheralConnectionState>

  /// All discovered service instances. Nil before discovery or after disconnect.
  @MainActor
  public var services: some AsyncObservableReadOnly<[Service]?> { _services }
  let _services = BluetoothState<[Service]?>(nil)

  /// Successful signal strength readings, in dBm.
  @MainActor
  public var rssi: some AsyncObservableUnwrappedStreamReadOnly<Int> { _rssi }
  let _rssi = BluetoothReading<Int>(nil)

  /// The underlying device. Prefer the actor's methods. Issuing competing commands
  /// or replacing the native delegate bypasses operation matching and cancellation.
  public private(set) var cbPeripheral: CBMPeripheral

  /// Accesses the underlying peripheral on its serial executor.
  public func withCBPeripheral<T>(fn: (CBMPeripheral) -> T) -> T {
    fn(cbPeripheral)
  }

  /// Optional observer of native callbacks. These callbacks run on this actor's
  /// executor after state updates. Native delegate parameters refer to live
  /// objects. Use `characteristic.value.stream` for snapshots of successful reads and notifications.
  public var delegate: CBMPeripheralDelegate?

  /// Registers or removes an observer of native callbacks.
  public func setDelegate(_ delegate: sending CBMPeripheralDelegate?) {
    self.delegate = delegate
  }

  var peripheralDelegate: PeripheralDelegate?
  var callbackSequence: UInt64 = 0
  var deferredStarts: [() -> Void] = []
  var ambiguousReads: Set<ObjectIdentifier> = []
  private var overflowed = false

  let retiredServices = NSHashTable<CBMService>.weakObjects()
  var knownServices: [ObjectIdentifier: Service] = [:]
  var knownCharacteristics: [ObjectIdentifier: Characteristic] = [:]

  var cancellations: [UUID: () -> Void] = [:]
  let serviceDiscoveries = PeripheralOperationQueue<[Service]>()
  let characteristicDiscoveries = PeripheralOperationQueue<[Characteristic]>()
  let reads = PeripheralOperationQueue<Data>()
  let rssiReads = PeripheralOperationQueue<Int>()
  let writes = PeripheralOperationQueue<Void>()
  let notificationChanges = PeripheralOperationQueue<Bool>()
  var pendingWrites: Deque<PendingWrite> = []

  init(
    cbPeripheral: CBMPeripheral,
    executor: BluetoothExecutor = BluetoothExecutor(label: "AsyncCoreBluetooth.Peripheral")
  ) {
    self.executor = executor
    self.cbPeripheral = cbPeripheral
    identifier = cbPeripheral.identifier
    _name = BluetoothState(cbPeripheral.name)
    let state: PeripheralConnectionState =
      switch cbPeripheral.state {
      case .connected: .connected
      case .connecting: .connecting
      case .disconnecting: .disconnecting
      case .disconnected: .disconnected(nil)
      @unknown default: .disconnected(nil)
      }
    _connectionState = BluetoothState(state)
    if state == .connected {
      let adapter = PeripheralDelegate(for: cbPeripheral)
      peripheralDelegate = adapter
      adapter.start(on: self)
      cbPeripheral.delegate = adapter
    }
  }

  deinit {
    if _services.current != nil { _services.update(nil) }
    for characteristic in knownCharacteristics.values {
      characteristic.invalidate(PeripheralOperationError.invalidated)
    }
    for service in knownServices.values {
      service.invalidate(PeripheralOperationError.invalidated)
    }
  }

  func setConnectionState(_ state: PeripheralConnectionState) {
    switch state {
    case .disconnected, .failedToConnect:
      flushCallbacks(stopping: true)
      endSession(error: PeripheralConnectionError.disconnectedWhileWorking)
      overflowed = false
    case .connected:
      if peripheralDelegate == nil && !overflowed {
        let adapter = PeripheralDelegate(for: cbPeripheral)
        peripheralDelegate = adapter
        adapter.start(on: self)
        cbPeripheral.delegate = adapter
        _name.update(cbPeripheral.name)
      }
    case .connecting, .disconnecting:
      break
    }
    _connectionState.update(state)
  }

  func callbackOverflow(session: UUID) {
    guard peripheralDelegate?.session == session else { return }
    overflowed = true
    endSession(error: PeripheralOperationError.callbackOverflow)
  }

  private func endSession(error: Error) {
    if let peripheralDelegate, cbPeripheral.delegate === peripheralDelegate {
      cbPeripheral.delegate = nil
    }
    peripheralDelegate = nil
    callbackSequence = 0
    serviceDiscoveries.fail(for: ObjectIdentifier(self), error: error)
    rssiReads.fail(for: ObjectIdentifier(self), error: error)
    invalidateServices(knownServices.values.map(\.service), error: error)
    retiredServices.removeAllObjects()
    _services.update(nil)
    _rssi.update(nil)
  }

  func requireConnected() throws {
    try Task.checkCancellation()
    flushCallbacks()
    guard !overflowed else { throw PeripheralOperationError.callbackOverflow }
    guard _connectionState.current == .connected, peripheralDelegate != nil else {
      throw PeripheralOperationError.notConnected
    }
  }

  /// Reads the current received signal strength in dBm. A failed request
  /// preserves the previous successful reading and throws the native error.
  @discardableResult
  public func readRSSI() async throws -> Int {
    try requireConnected()
    return try await perform(rssiReads, for: self) { $0.cbPeripheral.readRSSI() }
  }

  /// Reads a characteristic and publishes the result to its observers.
  ///
  /// Core Bluetooth uses the same callback for reads and notifications.
  /// While notifications are on, this throws `PeripheralOperationError.readWhileNotifying`.
  /// A pending subscription change throws `PeripheralOperationError.notificationChangeInProgress`.
  /// Observe `characteristic.value.stream` for notifications. It replays the last successful value if present.
  @discardableResult
  public func readValue(for characteristic: Characteristic) async throws -> Data {
    try validate(characteristic)
    let raw = characteristic.characteristic
    guard !notificationChanges.hasPending(for: raw) else {
      throw PeripheralOperationError.notificationChangeInProgress
    }
    guard !characteristic.notifying else { throw PeripheralOperationError.readWhileNotifying }
    guard !ambiguousReads.contains(ObjectIdentifier(raw)) else { throw PeripheralOperationError.ambiguousRead }
    guard characteristic.properties.contains(.read) else { throw PeripheralOperationError.unsupportedProperty }
    return try await perform(reads, for: raw) { $0.cbPeripheral.readValue(for: raw) }
  }

  /// Enables or disables notifications or indications and returns the confirmed
  /// state. Setting the current state again returns it without a device request.
  /// A pending read or subscription change on this instance must finish first.
  @discardableResult
  public func setNotifyValue(_ enabled: Bool, for characteristic: Characteristic) async throws -> Bool {
    try validate(characteristic)
    let raw = characteristic.characteristic
    guard !notificationChanges.hasPending(for: raw) else {
      throw PeripheralOperationError.notificationChangeInProgress
    }
    if characteristic.notifying == enabled { return enabled }
    guard !reads.hasPending(for: raw) else { throw PeripheralOperationError.readInProgress }
    guard !characteristic.properties.isDisjoint(with: [.notify, .indicate, .notifyEncryptionRequired, .indicateEncryptionRequired]) else {
      throw PeripheralOperationError.unsupportedProperty
    }
    return try await perform(notificationChanges, for: raw) { $0.cbPeripheral.setNotifyValue(enabled, for: raw) }
  }
}
