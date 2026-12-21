import CoreBluetooth
import Foundation

/// Owned by a single CentralManager. Looking up and creating a wrapper never suspends.
/// A scan, a connection, or the caller keeps its handles alive.
@BluetoothActor final class PeripheralStore {
  private struct Entry {
    weak var peripheral: Peripheral?
    weak var source: CBPeripheral?
    var issuedAfter: UInt64 = 0
    var needsRefresh = false
  }

  private var entries: [UUID: Entry] = [:]
  private var nextSweep = 256

  // Power-off retires the session, but the SDK object may still be valid.
  // Wait for fresh evidence before reactivating it.
  func didPowerOff() {
    for id in entries.keys { entries[id]?.needsRefresh = true }
  }

  func needsRefresh(_ peripheral: Peripheral) -> Bool {
    entries[peripheral.identifier]?.needsRefresh == true
  }

  func retrievedPeripheral(for source: CBPeripheral, owner: CentralManager) -> Peripheral {
    let device = peripheral(for: source, owner: owner)
    guard needsRefresh(device), device.cbPeripheral === source else { return device }
    entries[source.identifier]?.needsRefresh = false
    switch source.state {
    case .connected: device.setConnectionState(.connected)
    case .connecting: device.setConnectionState(.connecting)
    case .disconnecting: device.setConnectionState(.disconnecting)
    case .disconnected: break
    @unknown default: break
    }
    return device
  }

  func peripheral(for source: CBPeripheral, owner: CentralManager) -> Peripheral {
    if let entry = entries[source.identifier], let peripheral = entry.peripheral {
      // A delayed discovery of the same source must not refresh the session.
      // A different source can only replace an idle handle after power loss.
      guard entry.needsRefresh, entry.source !== source, owner.canIssueCommands else { return peripheral }
      switch peripheral.link.current.phase {
      case .connecting, .connected, .disconnecting: return peripheral
      case .disconnected, .failedToConnect: break
      }
    }
    if entries.count >= nextSweep { discardReleasedPeripherals() }
    let peripheral = Peripheral(cbPeripheral: source, owner: owner)
    entries[source.identifier] = Entry(peripheral: peripheral, source: source)
    return peripheral
  }

  func source(for peripheral: Peripheral) -> CBPeripheral? {
    guard let entry = entries[peripheral.identifier], entry.peripheral === peripheral else { return nil }
    return entry.source
  }

  func beginConnection(to peripheral: Peripheral, after sequence: UInt64) {
    entries[peripheral.identifier]?.needsRefresh = false
    entries[peripheral.identifier]?.issuedAfter = sequence
  }

  func activePeripheral(for source: CBPeripheral, sequence: UInt64) -> Peripheral? {
    guard let entry = entries[source.identifier], sequence > entry.issuedAfter,
      let peripheral = entry.peripheral
    else { return nil }
    switch peripheral.link.current.phase {
    case .disconnected, .failedToConnect: return nil
    case .connected, .connecting, .disconnecting: break
    }
    if source === entry.source { return peripheral }
    return nil
  }

  // Retrieval can construct a live local wrapper before we have issued any
  // commands. Invalidate it on loss without cancelling another client's link.
  func unownedActive(excluding managed: [UUID: Peripheral]) -> [Peripheral] {
    entries.compactMap { id, entry in
      guard managed[id] == nil, let handle = entry.peripheral else { return nil }
      switch handle.link.current.phase {
      case .disconnected, .failedToConnect: return nil
      case .connecting, .connected, .disconnecting: return handle
      }
    }
  }

  func discardReleasedPeripherals() {
    // A long advertisement scan can see many short-lived handles. Reclaim their keys
    // periodically. Space out sweeps when the caller really does retain a large set.
    entries = entries.filter { $0.value.peripheral != nil }
    nextSweep = max(256, entries.count * 2)
  }
}
