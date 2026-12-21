@preconcurrency import CoreBluetoothMock
import Foundation

/// Owned by a single CentralManager. Looking up and creating a wrapper never suspends.
/// A scan, a connection, or the caller keeps its handles alive.
struct PeripheralStore {
  private struct Entry {
    weak var peripheral: Peripheral?
    weak var source: CBMPeripheral?
    var issuedAfter: UInt64 = 0
  }

  private var entries: [UUID: Entry] = [:]

  mutating func peripheral(for source: CBMPeripheral, executor: BluetoothExecutor) -> Peripheral {
    if let entry = entries[source.identifier], let peripheral = entry.peripheral {
      // A native lookup may replace an expired CBPeripheral while keeping
      // its identifier. Preserve an active session until its terminal callback.
      switch peripheral._connectionState.current {
      case .disconnected, .failedToConnect:
        if !(source is CBMPeripheralNative) || sameDevice(source, entry.source) { return peripheral }
      case .connected, .connecting, .disconnecting:
        return peripheral
      }
    }
    let peripheral = Peripheral(cbPeripheral: source, executor: executor)
    entries[source.identifier] = Entry(peripheral: peripheral, source: source)
    return peripheral
  }

  func source(for peripheral: Peripheral) -> CBMPeripheral? {
    guard let entry = entries[peripheral.identifier], entry.peripheral === peripheral else { return nil }
    return entry.source
  }

  mutating func beginConnection(to peripheral: Peripheral, after sequence: UInt64) {
    entries[peripheral.identifier]?.issuedAfter = sequence
  }

  /// CBM can return a fresh adapter for the same retained native peripheral.
  func activePeripheral(for source: CBMPeripheral, sequence: UInt64) -> Peripheral? {
    guard let entry = entries[source.identifier], sequence > entry.issuedAfter,
      let peripheral = entry.peripheral
    else { return nil }
    switch peripheral._connectionState.current {
    case .disconnected, .failedToConnect: return nil
    case .connected, .connecting, .disconnecting: break
    }
    return sameDevice(source, entry.source) ? peripheral : nil
  }

  func sameDevice(_ source: CBMPeripheral, _ retained: CBMPeripheral?) -> Bool {
    if source === retained { return true }
    guard let a = source as? CBMPeripheralNative, let b = retained as? CBMPeripheralNative else { return false }
    return a.peripheral === b.peripheral
  }

  mutating func discardReleasedPeripherals() {
    entries = entries.filter { $0.value.peripheral != nil }
  }
}
