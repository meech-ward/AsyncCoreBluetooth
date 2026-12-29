import CoreBluetooth
import Foundation

extension Peripheral {
  struct PendingWrite {
    let id: OperationID
    let data: Data
    let characteristic: Characteristic
    let continuation: CheckedContinuation<Void, Error>
  }
}

@BluetoothActor
extension Peripheral.Connection {
  /// The maximum number of bytes that can be sent in a single write of this type.
  public func maximumWriteValueLength(for type: CBCharacteristicWriteType) throws -> Int {
    try validateSession()
    return peripheral.cbPeripheral.maximumWriteValueLength(for: type)
  }

  /// Writes a value and waits for the matching characteristic's acknowledgement.
  /// Cancellation that wins before handoff skips the command. Once handoff starts,
  /// the device may still apply the write even if the caller gets a cancellation or disconnect error.
  public func writeValueWithResponse(_ value: Data, for characteristic: Characteristic) async throws {
    try validateWrite(value, for: characteristic, type: .withResponse)
    let raw = characteristic.characteristic
    try await perform(peripheral.writes, for: raw) { peripheral in
      peripheral.cbPeripheral.writeValue(value, for: raw, type: .withResponse)
    }
  }

  /// Waits for local capacity and returns after passing the value to Core Bluetooth.
  /// The device does not acknowledge the command. Up to 256 writes can wait per
  /// peripheral. Cancellation that wins before handoff skips the queued write.
  /// Once handoff starts, the command cannot be withdrawn.
  public func writeValueWithoutResponse(_ value: Data, for characteristic: Characteristic) async throws {
    try validateWrite(value, for: characteristic, type: .withoutResponse)
    try await peripheral.waitForOperation(in: session) { id, continuation in
      peripheral.pendingWrites.append(
        Peripheral.PendingWrite(id: id, data: value, characteristic: characteristic, continuation: continuation)
      )
      peripheral.drainWrites()
    }
  }

  private func validateWrite(_ value: Data, for characteristic: Characteristic, type: CBCharacteristicWriteType) throws
  {
    try validate(characteristic)
    guard characteristic.properties.contains(type == .withResponse ? .write : .writeWithoutResponse) else {
      throw PeripheralOperationError.unsupportedProperty
    }
    let maximum = peripheral.cbPeripheral.maximumWriteValueLength(for: type)
    guard value.count <= maximum else { throw PeripheralOperationError.writeTooLong(maximum: maximum) }
    if type == .withoutResponse && peripheral.pendingWrites.count >= 256 {
      throw PeripheralOperationError.writeQueueFull
    }
  }
}

extension Peripheral {
  func drainWrites() {
    // A previous submission can release the manager before the batch ends.
    while !pendingWrites.isEmpty, peripheralDelegate?.canIssueCommands == true,
      _connectionState.current == .connected, cbPeripheral.canSendWriteWithoutResponse
    {
      let write = pendingWrites.removeFirst()
      guard write.id.commit() else {
        write.continuation.resume(throwing: CancellationError())
        continue
      }
      cbPeripheral.writeValue(write.data, for: write.characteristic.characteristic, type: .withoutResponse)
      write.continuation.resume()
    }
  }

  func failPendingWrites(for invalidated: Set<ObjectIdentifier>, error: Error) {
    pendingWrites.removeAll { write in
      guard invalidated.contains(ObjectIdentifier(write.characteristic.characteristic)) else { return false }
      write.continuation.resume(throwing: error)
      return true
    }
  }
}
