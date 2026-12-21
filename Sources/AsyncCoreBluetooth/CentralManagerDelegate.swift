@preconcurrency import CoreBluetoothMock
import DequeModule
import Foundation
import os

/// A single consumer applies callbacks in delivery order, even when processing one
/// of them requires a hop to a peripheral actor. Never retain the owner while idle.
final class CentralManagerDelegate: CBMCentralManagerDelegate, Sendable {
  // CBMPeripheral and the two SDK dictionaries have no Sendable conformance.
  // Keep these inputs private to the delegate-to-manager handoff. The manager
  // and its peripherals run on the same serial queue as native delivery.
  enum Callback: @unchecked Sendable {
    case state(CBMManagerState)
    case restore([String: Any], scanID: UUID?)
    case discovery(CBMPeripheral, [String: Any], NSNumber, scanID: UUID)
    case connected(CBMPeripheral, sequence: UInt64)
    case failed(CBMPeripheral, Error?, sequence: UInt64)
    case disconnected(CBMPeripheral, timestamp: CFAbsoluteTime?, isReconnecting: Bool, error: Error?, sequence: UInt64)
    case connection(CBMConnectionEvent, CBMPeripheral)
    case authorization(CBMPeripheral)
  }

  // Only the wake-up signal can coalesce. Keep the actual callbacks in order
  // so ending a scan can discard its backlog without dropping control events.
  private struct Inbox: Sendable {
    var callbacks: Deque<Callback> = []
    var scanID: UUID?
    var discoveries = 0
    var pendingPowerLosses = 0
    var connectionSequence: UInt64 = 0

    mutating func pop() -> Callback? {
      let callback = callbacks.popFirst()
      if case .discovery = callback { discoveries -= 1 }
      return callback
    }

    mutating func nextConnectionSequence() -> UInt64 {
      connectionSequence += 1
      return connectionSequence
    }
  }

  private let inbox = OSAllocatedUnfairLock(initialState: Inbox())
  private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private let consumer: Task<Void, Never>

  init(centralManager: CentralManager) {
    consumer = Task { [weak centralManager, inbox, stream = wake.stream] in
      for await _ in stream {
        while let callback = inbox.withLock({ $0.pop() }) {
          guard let centralManager, !Task.isCancelled else { return }
          await centralManager.receive(callback)
        }
      }
    }
  }

  deinit {
    consumer.cancel()
    wake.continuation.finish()
  }

  private func capture(_ makeCallback: (inout Inbox) -> Callback?) {
    // The nonescaping factory runs on this delegate thread. Only the
    // resulting Callback crosses into the asynchronous consumer.
    let shouldWake = inbox.withLockUnchecked { inbox in
      guard let callback = makeCallback(&inbox) else { return false }
      inbox.callbacks.append(callback)
      return inbox.callbacks.count == 1
    }
    if shouldWake { wake.continuation.yield() }
  }

  var lastConnectionSequence: UInt64 { inbox.withLock { $0.connectionSequence } }

  var hasPendingPowerLoss: Bool { inbox.withLock { $0.pendingPowerLosses > 0 } }

  func didProcessPowerLoss() {
    inbox.withLock { $0.pendingPowerLosses -= 1 }
  }

  func setScanID(_ id: UUID) {
    inbox.withLock { $0.scanID = id }
  }

  func isActiveScan(_ id: UUID) -> Bool {
    inbox.withLock { $0.scanID == id }
  }

  // A consumer can disappear on any executor. Mark the scan as abandoned
  // synchronously, before scheduling the actual radio stop on the manager.
  func endScan(_ id: UUID) {
    let retired = inbox.withLock { inbox -> Deque<Callback>? in
      guard inbox.scanID == id else { return nil }
      inbox.scanID = nil
      guard inbox.discoveries > 0 else { return nil }
      let previous = inbox.callbacks
      inbox.callbacks.removeAll {
        if case .discovery = $0 {
          true
        }
        else {
          false
        }
      }
      inbox.discoveries = 0
      return previous
    }
    // Releasing an arbitrary advertisement payload can run client deinitializers.
    withExtendedLifetime(retired) {}
  }

  func centralManagerDidUpdateState(_ central: CBMCentralManager) {
    let state = central.state
    capture { inbox in
      if state != .poweredOn { inbox.pendingPowerLosses += 1 }
      return .state(state)
    }
  }

  func centralManager(_ central: CBMCentralManager, willRestoreState dict: [String: Any]) {
    let scanID = central.isScanning ? UUID() : nil
    capture { inbox in
      if let scanID { inbox.scanID = scanID }
      return .restore(dict, scanID: scanID)
    }
  }

  func centralManager(_ central: CBMCentralManager, didDiscover peripheral: CBMPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
    capture { inbox in
      guard let id = inbox.scanID, inbox.discoveries < 256 else { return nil }
      inbox.discoveries += 1
      return .discovery(peripheral, advertisementData, rssi, scanID: id)
    }
  }

  func centralManager(_ central: CBMCentralManager, didConnect peripheral: CBMPeripheral) {
    capture { .connected(peripheral, sequence: $0.nextConnectionSequence()) }
  }

  func centralManager(_ central: CBMCentralManager, didFailToConnect peripheral: CBMPeripheral, error: Error?) {
    capture { .failed(peripheral, error, sequence: $0.nextConnectionSequence()) }
  }

  func centralManager(_ central: CBMCentralManager, didDisconnectPeripheral peripheral: CBMPeripheral, error: Error?) {
    capture { .disconnected(peripheral, timestamp: nil, isReconnecting: false, error: error, sequence: $0.nextConnectionSequence()) }
  }

  func centralManager(_ central: CBMCentralManager, didDisconnectPeripheral peripheral: CBMPeripheral, timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
    capture { .disconnected(peripheral, timestamp: timestamp, isReconnecting: isReconnecting, error: error, sequence: $0.nextConnectionSequence()) }
  }

  func centralManager(_ central: CBMCentralManager, connectionEventDidOccur event: CBMConnectionEvent, for peripheral: CBMPeripheral) {
    capture { _ in .connection(event, peripheral) }
  }

  func centralManager(_ central: CBMCentralManager, didUpdateANCSAuthorizationFor peripheral: CBMPeripheral) {
    capture { _ in .authorization(peripheral) }
  }
}
