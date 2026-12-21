import CoreBluetooth
import CoreBluetoothMock
import Foundation

extension Peripheral {
  struct PendingWrite {
    let data: Data
    let characteristic: Characteristic
  }

  /// Returns the largest payload, in bytes, for one write of the specified type.
  ///
  /// Use the same type as the write you intend to send. The two limits can
  /// differ. Core Bluetooth already accounts for protocol overhead. Use this
  /// count directly without subtracting a header or treating it as an ATT MTU.
  public func maximumWriteValueLength(for type: CBCharacteristicWriteType) -> Int {
    cbPeripheral.maximumWriteValueLength(for: type)
  }

  /// Writes a value and waits for the matching characteristic's acknowledgement.
  /// The device may still apply an issued write after the waiting task is cancelled.
  public func writeValueWithResponse(_ value: Data, for characteristic: Characteristic) async throws {
    try validateWrite(value, for: characteristic, type: .withResponse)
    let raw = characteristic.characteristic
    try await perform(writes, for: raw) { peripheral in
      peripheral.cbPeripheral.writeValue(value.zeroBased, for: raw, type: .withResponse)
    }
  }

  /// Queues a command until Core Bluetooth has transmit capacity.
  /// A peripheral can hold up to 256 pending commands. Local rejections
  /// update the characteristic's error. The device sends no acknowledgement.
  public func writeValueWithoutResponse(_ value: Data, for characteristic: Characteristic) {
    do {
      try validateWrite(value, for: characteristic, type: .withoutResponse)
      pendingWrites.append(PendingWrite(data: value.zeroBased, characteristic: characteristic))
      drainWrites()
    }
    catch {
      // Never mutate a different peripheral's characteristic on this executor.
      guard knownCharacteristics[ObjectIdentifier(characteristic.characteristic)] === characteristic else { return }
      characteristic.update(writeError: error)
    }
  }

  private func validateWrite(_ value: Data, for characteristic: Characteristic, type: CBCharacteristicWriteType) throws {
    try validate(characteristic)
    guard characteristic.properties.contains(type == .withResponse ? .write : .writeWithoutResponse) else {
      throw PeripheralOperationError.unsupportedProperty
    }
    let maximum = maximumWriteValueLength(for: type)
    guard value.count <= maximum else { throw PeripheralOperationError.writeTooLong(maximum: maximum) }
    if type == .withoutResponse && pendingWrites.count >= 256 {
      throw PeripheralOperationError.writeQueueFull
    }
  }

  func drainWrites() {
    guard peripheralDelegate?.isAccepting == true else { return }
    while !pendingWrites.isEmpty, _connectionState.current == .connected, cbPeripheral.canSendWriteWithoutResponse {
      let write = pendingWrites.removeFirst()
      cbPeripheral.writeValue(write.data, for: write.characteristic.characteristic, type: .withoutResponse)
      write.characteristic.update(writeError: nil)
    }
  }

  func discardPendingWrites(for invalidated: Set<ObjectIdentifier>) {
    pendingWrites.removeAll { invalidated.contains(ObjectIdentifier($0.characteristic.characteristic)) }
  }
}

private extension Data {
  // Nordic 1.1.2 indexes commands and Blinky LED requests from zero, even for slices.
  var zeroBased: Data { startIndex == 0 ? self : Data(self) }
}
