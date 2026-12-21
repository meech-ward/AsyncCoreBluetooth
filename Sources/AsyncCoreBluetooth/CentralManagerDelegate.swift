import CoreBluetooth
import DequeModule
import Foundation
import Synchronization

/// Callbacks stay on the radio actor throughout delivery. The idle reader holds the owner weakly.
@BluetoothActor class CentralManagerDelegate: NSObject, @BluetoothActor CBCentralManagerDelegate {
  enum Callback {
    case state(CBManagerState)
    case restore([String: Any], scanID: UUID?)
    case lostAdvertisements(scanID: UUID)
    case advertisementReaderFull(scanID: UUID)
    case discovery(CBPeripheral, name: String?, [String: Any], NSNumber, scanID: UUID)
    case connected(CBPeripheral, sequence: UInt64)
    case failed(CBPeripheral, Error?, sequence: UInt64)
    case disconnected(CBPeripheral, timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?, sequence: UInt64)
    #if !os(macOS)
      case connection(CBConnectionEvent, CBPeripheral)
      case authorization(CBPeripheral, Bool?)
    #endif
  }

  // Only the wake-up signal can coalesce. Keep the actual callbacks in order
  // so ending a scan can discard its backlog without dropping control events.
  private struct Inbox {
    var callbacks: Deque<Callback> = []
    var scanID: UUID?
    var discoveries = 0
    var pendingLoss: UUID?
    var pendingPowerLosses = 0
    var connectionSequence: UInt64 = 0

    mutating func pop() -> Callback? {
      let callback = callbacks.popFirst()
      if case .discovery = callback { discoveries -= 1 }
      if case .lostAdvertisements(let id) = callback, pendingLoss == id { pendingLoss = nil }
      return callback
    }

    mutating func nextConnectionSequence() -> UInt64 {
      connectionSequence += 1
      return connectionSequence
    }
  }

  private var inbox = Inbox()
  private nonisolated let activeScan = Mutex<UUID?>(nil)
  private func edit<T>(_ body: (inout Inbox) -> T) -> T { body(&inbox) }

  private weak var owner: CentralManager?
  private var installed = false
  private var applying = false
  private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private var consumer: Task<Void, Never>?

  init(centralManager: CentralManager) {
    owner = centralManager
    super.init()
    consumer = Task { [weak self, stream = wake.stream] in
      for await _ in stream { self?.applyPending() }
    }
  }

  deinit {
    consumer?.cancel()
    wake.continuation.finish()
  }

  // Before the manager getter stores its return value, an inline callback
  // must not ask it to initialize a second manager.
  func didInstallManager() {
    installed = true
    if !inbox.callbacks.isEmpty { applyPending() }
  }

  // A nested delegate entry appends behind previously accepted callbacks.
  // Never call the owner from inside a mutable access to the inbox.
  private func applyPending() {
    guard installed, !applying else { return }
    applying = true
    defer { applying = false }
    while let next = inbox.pop(), let owner {
      owner.receive(next)
    }
  }

  private func capture(_ makeCallback: (inout Inbox) -> Callback?) {
    guard let callback = makeCallback(&inbox) else { return }
    inbox.callbacks.append(callback)
    owner?.stopCommandsIfNeeded(for: callback)
    switch callback {
    // Install the restored peripheral delegate before the next callback on
    // this queue. The normal wake task can run after the first value arrives.
    case .restore, .disconnected, .failed: applyPending()
    case .state(let state) where state != .poweredOn: applyPending()
    default:
      if inbox.callbacks.count == 1 { wake.continuation.yield() }
    }
  }

  var lastConnectionSequence: UInt64 { edit { $0.connectionSequence } }

  var hasPendingPowerLoss: Bool { edit { $0.pendingPowerLosses > 0 } }

  func didProcessPowerLoss() {
    edit { $0.pendingPowerLosses -= 1 }
  }

  func setScanID(_ id: UUID) {
    activeScan.withLock { $0 = id }
    inbox.scanID = id
  }

  func isActiveScan(_ id: UUID) -> Bool {
    activeScan.withLock { $0 == id }
  }

  // Cancellation can be called off the executor. Reclaim SDK payloads only on the actor.
  nonisolated func abandonScan(_ id: UUID) {
    activeScan.withLock { if $0 == id { $0 = nil } }
  }

  // Called while processing a discovery. A slow reader must not discard discoveries
  // or loss markers already captured for the manager's independent subscribers.
  func stopAfterPendingCallbacks(_ id: UUID) {
    precondition(applying)
    inbox.callbacks.append(.advertisementReaderFull(scanID: id))
  }

  func endScan(_ id: UUID) {
    abandonScan(id)
    let retired = edit { inbox -> Deque<Callback>? in
      guard inbox.scanID == id else { return nil }
      inbox.scanID = nil
      guard inbox.discoveries > 0 || inbox.pendingLoss != nil else { return nil }
      let previous = inbox.callbacks
      inbox.callbacks.removeAll {
        switch $0 {
        case .discovery, .lostAdvertisements: true
        default: false
        }
      }
      inbox.pendingLoss = nil
      inbox.discoveries = 0
      return previous
    }
    // Releasing an arbitrary advertisement payload can run client deinitializers.
    withExtendedLifetime(retired) {}
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    let state = central.state
    capture { inbox in
      if state != .poweredOn { inbox.pendingPowerLosses += 1 }
      return .state(state)
    }
  }

  fileprivate func restore(_ central: CBCentralManager, dictionary dict: [String: Any]) {
    let scanID = central.isScanning ? UUID() : nil
    if let scanID { setScanID(scanID) }
    capture { inbox in
      return .restore(dict, scanID: scanID)
    }
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi: NSNumber
  ) {
    capture { inbox in
      guard let id = inbox.scanID else { return nil }
      guard inbox.discoveries < 256 else {
        // Keep one marker in callback order, even under sustained overload.
        guard inbox.pendingLoss != id else { return nil }
        inbox.pendingLoss = id
        return .lostAdvertisements(scanID: id)
      }
      inbox.discoveries += 1
      return .discovery(peripheral, name: peripheral.name, advertisementData, rssi, scanID: id)
    }
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    capture { .connected(peripheral, sequence: $0.nextConnectionSequence()) }
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    capture { .failed(peripheral, error, sequence: $0.nextConnectionSequence()) }
  }

  // Implement only the timestamped selector. On macOS, offering both can
  // select the older callback and hide the system's reconnect decision.
  func centralManager(
    _ central: CBCentralManager,
    didDisconnectPeripheral peripheral: CBPeripheral,
    timestamp: CFAbsoluteTime,
    isReconnecting: Bool,
    error: Error?
  ) {
    capture {
      .disconnected(
        peripheral,
        timestamp: timestamp,
        isReconnecting: isReconnecting,
        error: error,
        sequence: $0.nextConnectionSequence()
      )
    }
  }

  #if !os(macOS)
    func centralManager(
      _ central: CBCentralManager,
      connectionEventDidOccur event: CBConnectionEvent,
      for peripheral: CBPeripheral
    ) {
      capture { _ in .connection(event, peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didUpdateANCSAuthorizationFor peripheral: CBPeripheral) {
      let authorized = peripheral.ancsAuthorized
      capture { _ in .authorization(peripheral, authorized) }
    }
  #endif
}

/// Only a manager configured for restoration should advertise this optional selector.
@BluetoothActor final class RestoringCentralManagerDelegate: CentralManagerDelegate {
  @objc(centralManager:willRestoreState:)
  func centralManager(_ central: CBCentralManager, willRestoreState dictionary: [String: Any]) {
    restore(central, dictionary: dictionary)
  }
}
