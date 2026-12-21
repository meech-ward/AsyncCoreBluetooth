import CoreBluetooth
import CoreBluetoothMock
import Foundation
import os

/// Forward the live descriptor on the same serial executor as the native callback.
private struct DescriptorHandle: @unchecked Sendable {
  let descriptor: CBMDescriptor
}

struct DiscoveredCharacteristic: Sendable {
  let characteristic: CBMCharacteristic
  let isNotifying: Bool

  init(_ characteristic: CBMCharacteristic) {
    self.characteristic = characteristic
    // Nordic captures this per native instance. The two discovery arrays
    // can differ in order, even for characteristics with the same UUID.
    isNotifying = characteristic.isNotifying
  }
}

private enum PeripheralEvent: Sendable {
  case name(String?)
  case invalidated([CBMService])
  case rssi(Int, Error?)
  case services([CBMService]?, Error?)
  case includedServices(CBMService, Error?)
  case characteristics(CBMService, [DiscoveredCharacteristic]?, Error?)
  case value(CBMCharacteristic, Data?, Error?)
  case write(CBMCharacteristic, Error?)
  case notificationState(CBMCharacteristic, Bool, Error?)
  case descriptors(CBMCharacteristic, Error?)
  case descriptorValue(DescriptorHandle, Error?)
  case descriptorWrite(DescriptorHandle, Error?)
  case ready
  case opened(CBML2CAPChannel?, Error?)
}

/// Each connection has its own delegate and one ordered consumer. Backlogged
/// callbacks retain their original session even if the same peripheral reconnects.
final class PeripheralDelegate: NSObject, CBMPeripheralDelegate {
  fileprivate struct Buffer: Sendable {
    var events: [PeripheralEvent] = []
    var sequence: UInt64 = 0
    var stopped = false
    var overflowed = false
  }

  let session = UUID()
  private let source: ObjectIdentifier
  private let buffer = OSAllocatedUnfairLock(initialState: Buffer())
  // Only the wake-up signal may coalesce. The buffer keeps every accepted
  // callback, including consecutive equal values, in delegate order.
  private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private var consumer: Task<Void, Never>?

  var sequence: UInt64 { buffer.withLock { $0.sequence } }
  var isAccepting: Bool { buffer.withLock { !$0.stopped } }

  init(for peripheral: CBMPeripheral) {
    source = ObjectIdentifier(peripheral)
  }

  func start(on peripheral: Peripheral) {
    consumer = Task { [weak peripheral, stream = wake.stream, session] in
      for await _ in stream {
        guard let peripheral, !Task.isCancelled else { return }
        await peripheral.drainCallbacks(session: session)
      }
    }
  }

  deinit {
    consumer?.cancel()
    wake.continuation.finish()
  }

  fileprivate func takePending(stopping: Bool) -> Buffer {
    buffer.withLock { buffer in
      if stopping { buffer.stopped = true }
      defer { buffer.events = [] }
      return buffer
    }
  }

  private func capture(_ peripheral: CBMPeripheral, _ event: PeripheralEvent) {
    guard ObjectIdentifier(peripheral) == source else { return }
    let shouldWake = buffer.withLock { buffer in
      guard !buffer.stopped else { return false }
      guard buffer.events.count < 4096 else {
        // Losing an acknowledgement could complete the wrong operation.
        // Drain the accepted prefix and retire this session.
        buffer.stopped = true
        buffer.overflowed = true
        return true
      }
      buffer.events.append(event)
      buffer.sequence += 1
      return buffer.events.count == 1
    }
    if shouldWake { wake.continuation.yield() }
  }

  func peripheralDidUpdateName(_ peripheral: CBMPeripheral) {
    capture(peripheral, .name(peripheral.name))
  }

  func peripheral(_ peripheral: CBMPeripheral, didModifyServices invalidatedServices: [CBMService]) {
    capture(peripheral, .invalidated(invalidatedServices))
  }

  func peripheral(_ peripheral: CBMPeripheral, didReadRSSI rssi: NSNumber, error: Error?) {
    capture(peripheral, .rssi(rssi.intValue, error))
  }

  // Nordic 1.1.2 leaves the array nil for an empty discovery. Distinguish a
  // successful mock callback from a failed or missing native discovery.
  private func discovered<T>(_ items: [T]?, on peripheral: CBMPeripheral, error: Error?) -> [T]? {
    guard peripheral is CBMPeripheralMock, error == nil else { return items }
    return items ?? []
  }

  func peripheral(_ peripheral: CBMPeripheral, didDiscoverServices error: Error?) {
    capture(peripheral, .services(discovered(peripheral.services, on: peripheral, error: error), error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didDiscoverIncludedServicesFor service: CBMService, error: Error?) {
    capture(peripheral, .includedServices(service, error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didDiscoverCharacteristicsFor service: CBMService, error: Error?) {
    let values = discovered(service.characteristics, on: peripheral, error: error)?.map(DiscoveredCharacteristic.init)
    capture(peripheral, .characteristics(service, values, error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didUpdateValueFor characteristic: CBMCharacteristic, error: Error?) {
    capture(peripheral, .value(characteristic, characteristic.value, error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didWriteValueFor characteristic: CBMCharacteristic, error: Error?) {
    capture(peripheral, .write(characteristic, error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didUpdateNotificationStateFor characteristic: CBMCharacteristic, error: Error?) {
    capture(peripheral, .notificationState(characteristic, characteristic.isNotifying, error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didDiscoverDescriptorsFor characteristic: CBMCharacteristic, error: Error?) {
    capture(peripheral, .descriptors(characteristic, error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didUpdateValueFor descriptor: CBMDescriptor, error: Error?) {
    capture(peripheral, .descriptorValue(DescriptorHandle(descriptor: descriptor), error))
  }

  func peripheral(_ peripheral: CBMPeripheral, didWriteValueFor descriptor: CBMDescriptor, error: Error?) {
    capture(peripheral, .descriptorWrite(DescriptorHandle(descriptor: descriptor), error))
  }

  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBMPeripheral) {
    capture(peripheral, .ready)
  }

  func peripheral(_ peripheral: CBMPeripheral, didOpen channel: CBML2CAPChannel?, error: Error?) {
    capture(peripheral, .opened(channel, error))
  }
}

extension Peripheral {
  /// Called only on the peripheral executor, including at the disconnect
  /// boundary. A central callback cannot overtake events already captured.
  func flushCallbacks(stopping: Bool = false) {
    guard let session = peripheralDelegate?.session else { return }
    drainCallbacks(session: session, stopping: stopping)
  }

  fileprivate func drainCallbacks(session: UUID, stopping: Bool = false) {
    guard let adapter = peripheralDelegate, adapter.session == session else { return }
    let pending = adapter.takePending(stopping: stopping)
    for event in pending.events {
      callbackSequence += 1
      receive(event)
    }
    let starts = deferredStarts
    deferredStarts.removeAll(keepingCapacity: true)
    if pending.overflowed { callbackOverflow(session: session) }
    guard !pending.stopped else { return }
    for start in starts { start() }
    if !pendingWrites.isEmpty { drainWrites() }
  }

  private func receive(_ event: PeripheralEvent) {
    switch event {
    case .name(let name):
      _name.update(name)
      delegate?.peripheralDidUpdateName(cbPeripheral)
    case .invalidated(let invalidated):
      invalidateServices(invalidated, error: PeripheralOperationError.invalidated)
      delegate?.peripheral(cbPeripheral, didModifyServices: invalidated)
    case .rssi(let value, let error):
      if let error {
        complete(rssiReads, for: self, with: .failure(error))
      }
      else {
        _rssi.update(value)
        complete(rssiReads, for: self, with: .success(value))
      }
      delegate?.peripheral(cbPeripheral, didReadRSSI: NSNumber(value: value), error: error)
    case .services(let services, let error):
      discoveredServices(services, error: error)
      delegate?.peripheral(cbPeripheral, didDiscoverServices: error)
    case .includedServices(let service, let error):
      delegate?.peripheral(cbPeripheral, didDiscoverIncludedServicesFor: service, error: error)
    case .characteristics(let service, let characteristics, let error):
      discoveredCharacteristics(characteristics, for: service, error: error)
      delegate?.peripheral(cbPeripheral, didDiscoverCharacteristicsFor: service, error: error)
    case .value(let raw, let value, let error):
      if let characteristic = registered(raw) {
        let result: Result<Data, Error>
        if let error {
          result = .failure(error)
        }
        else if let value {
          result = .success(value)
        }
        else {
          result = .failure(AsyncCoreBluetoothError.unexpectedNilData)
        }
        characteristic.update(result: result)
        complete(reads, for: characteristic.characteristic, with: result)
      }
      delegate?.peripheral(cbPeripheral, didUpdateValueFor: raw, error: error)
    case .write(let raw, let error):
      if let characteristic = registered(raw) {
        characteristic.update(writeError: error)
        complete(writes, for: characteristic.characteristic, with: error.map(Result.failure) ?? .success(()))
      }
      delegate?.peripheral(cbPeripheral, didWriteValueFor: raw, error: error)
    case .notificationState(let raw, let enabled, let error):
      if let characteristic = registered(raw) {
        characteristic.update(isNotifying: enabled, error: error)
        // Subscription changes made through a raw delegate can also arrive
        // during a read. No later value can identify which operation sent it.
        if enabled && reads.hasPending(for: characteristic.characteristic) {
          let key = ObjectIdentifier(characteristic.characteristic)
          ambiguousReads.insert(key)
          reads.fail(for: key, error: PeripheralOperationError.readWhileNotifying)
        }
        complete(notificationChanges, for: characteristic.characteristic, with: error.map(Result.failure) ?? .success(enabled))
      }
      delegate?.peripheral(cbPeripheral, didUpdateNotificationStateFor: raw, error: error)
    case .descriptors(let characteristic, let error):
      delegate?.peripheral(cbPeripheral, didDiscoverDescriptorsFor: characteristic, error: error)
    case .descriptorValue(let handle, let error):
      delegate?.peripheral(cbPeripheral, didUpdateValueFor: handle.descriptor, error: error)
    case .descriptorWrite(let handle, let error):
      delegate?.peripheral(cbPeripheral, didWriteValueFor: handle.descriptor, error: error)
    case .ready:
      delegate?.peripheralIsReady(toSendWriteWithoutResponse: cbPeripheral)
    case .opened(let channel, let error):
      delegate?.peripheral(cbPeripheral, didOpen: channel, error: error)
    }
  }
}
