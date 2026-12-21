internal import AsyncEvents
internal import AsyncObservable
import CoreBluetooth
import DequeModule
import Foundation
import os

/// Native descriptor references are opaque handles. Snapshot their mutable values
/// on the delegate queue before forwarding them to the owning peripheral.
struct DescriptorHandle {
  let descriptor: CBDescriptor
}

struct DiscoveredCharacteristic {
  let characteristic: CBCharacteristic
  let isNotifying: Bool

  init(_ characteristic: CBCharacteristic, notifying: Bool? = nil) {
    self.characteristic = characteristic
    isNotifying = notifying ?? characteristic.isNotifying
  }
}

private enum PeripheralEvent {
  case name(String?)
  case invalidated([CBService])
  case rssi(Int, Error?)
  case services([CBService]?, Error?)
  case includedServices(CBService, [CBService]?, Error?)
  case characteristics(CBService, [DiscoveredCharacteristic]?, Error?)
  case value(CBCharacteristic, Data?, Bool, Error?)
  case write(CBCharacteristic, Error?)
  case notificationState(CBCharacteristic, Bool, Error?)
  case descriptors(CBCharacteristic, [DescriptorHandle]?, Error?)
  case descriptorValue(DescriptorHandle, Result<DescriptorValue, Error>, Error?)
  case descriptorWrite(DescriptorHandle, Error?)
  case ready
  case opened(CBL2CAPChannel?, Error?)
}

/// Each connection has its own delegate and one ordered consumer. Backlogged
/// callbacks retain their original session even if the same peripheral reconnects.
@BluetoothActor final class PeripheralDelegate: NSObject, @BluetoothActor CBPeripheralDelegate {
  let session = UUID()
  private let source: ObjectIdentifier
  private weak var owner: CentralManager?
  // Retain the expected PSM on this delegate even when the session retires.
  // Clear on capture so an accepted channel always belongs to its recipient.
  var pendingChannelPSM: CBL2CAPPSM?
  private(set) var sequence: UInt64 = 0
  private var stopped = false
  fileprivate private(set) var overflowed = false
  fileprivate var draining = false
  fileprivate var events: Deque<PeripheralEvent> = []
  // Only the wake-up signal may coalesce. The buffer keeps every accepted
  // callback, including consecutive equal values, in delegate order.
  private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  private var consumer: Task<Void, Never>?

  func stopAccepting() { stopped = true }
  var isAccepting: Bool { owner != nil && !stopped }
  // Restoration can deliver a connected handle before the initial power
  // notification. Keep receiving callbacks, but wait to submit local work.
  var canIssueCommands: Bool { !stopped && owner?.canIssueCommands == true }

  init(for peripheral: CBPeripheral, owner: CentralManager) {
    self.owner = owner
    source = ObjectIdentifier(peripheral)
  }

  func start(on peripheral: Peripheral) {
    consumer = Task { [weak peripheral, stream = wake.stream, session] in
      for await _ in stream {
        guard let peripheral, !Task.isCancelled else { return }
        peripheral.drainCallbacks(session: session)
      }
    }
  }

  deinit {
    consumer?.cancel()
    wake.continuation.finish()
  }

  @discardableResult
  private func capture(_ peripheral: CBPeripheral, _ event: PeripheralEvent) -> Bool {
    guard ObjectIdentifier(peripheral) == source, isAccepting else { return false }
    guard events.count < 4096 else {
      // Losing an acknowledgement could complete the wrong operation.
      // Drain the accepted prefix and retire this session.
      stopped = true
      overflowed = true
      wake.continuation.yield()
      return false
    }
    events.append(event)
    sequence += 1
    if events.count == 1 { wake.continuation.yield() }
    return true
  }

  func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
    capture(peripheral, .name(peripheral.name))
  }

  func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
    capture(peripheral, .invalidated(invalidatedServices))
  }

  func peripheral(_ peripheral: CBPeripheral, didReadRSSI rssi: NSNumber, error: Error?) {
    capture(peripheral, .rssi(rssi.intValue, error))
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    capture(peripheral, .services(peripheral.services, error))
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverIncludedServicesFor service: CBService, error: Error?) {
    capture(peripheral, .includedServices(service, service.includedServices, error))
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    let values = service.characteristics?.map { DiscoveredCharacteristic($0) }
    capture(peripheral, .characteristics(service, values, error))
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    capture(peripheral, .value(characteristic, characteristic.value, characteristic.isNotifying, error))
  }

  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    capture(peripheral, .write(characteristic, error))
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    capture(peripheral, .notificationState(characteristic, characteristic.isNotifying, error))
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?)
  {
    capture(peripheral, .descriptors(characteristic, characteristic.descriptors?.map(DescriptorHandle.init), error))
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
    capture(
      peripheral,
      .descriptorValue(
        DescriptorHandle(descriptor: descriptor),
        DescriptorValue.read(descriptor.value, error: error),
        error
      )
    )
  }

  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
    capture(peripheral, .descriptorWrite(DescriptorHandle(descriptor: descriptor), error))
  }

  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
    capture(peripheral, .ready)
  }

  func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
    guard ObjectIdentifier(peripheral) == source else { return }
    let expected = pendingChannelPSM != nil && (channel == nil || channel?.psm == pendingChannelPSM)
    if expected { pendingChannelPSM = nil }
    let accepted = capture(peripheral, .opened(channel, error))
    if !accepted, expected, let channel {
      channel.inputStream.close()
      channel.outputStream.close()
    }
  }
}

extension Peripheral {
  /// Called only on the Bluetooth executor, including at the disconnect
  /// boundary. A central callback cannot overtake packets already captured.
  func flushCallbacks(stopping: Bool = false) {
    guard let session = peripheralDelegate?.session else { return }
    drainCallbacks(session: session, stopping: stopping)
  }

  fileprivate func drainCallbacks(session: UUID, stopping: Bool = false) {
    guard let adapter = peripheralDelegate, adapter.session == session else { return }
    // A forwarded delegate can synchronously query the link. Only the outer
    // drain may resume commands. A nested disconnect must still consume the
    // accepted tail before tearing down the session.
    if stopping {
      adapter.stopAccepting()
    }
    else if adapter.draining {
      return
    }
    adapter.draining = true
    defer { adapter.draining = false }
    while let event = adapter.events.popFirst() {
      callbackSequence += 1
      receive(event, session: Session(id: session))
    }
    guard peripheralDelegate === adapter else { return }
    let starts = deferredStarts
    deferredStarts.removeAll(keepingCapacity: true)
    if adapter.overflowed { callbackOverflow(session: session) }
    guard adapter.isAccepting else { return }
    for start in starts { start() }
    if !pendingWrites.isEmpty { drainWrites() }
  }

  private func restorationGroup(for raw: CBCharacteristic) -> NotificationGroup? {
    guard !notificationGroups.isEmpty, let service = raw.service,
      !retiredServices.allObjects.contains(where: { $0 === service })
    else { return nil }
    return notificationGroups[.init(service: BluetoothUUID(service.uuid), field: BluetoothUUID(raw.uuid))]
  }

  private func receive(_ event: PeripheralEvent, session: Session) {
    switch event {
    case .name(let name):
      _name.send(name)
      delegate?.peripheralDidUpdateName?(cbPeripheral)
    case .invalidated(let invalidated):
      for (path, group) in notificationGroups
      where invalidated.contains(where: { BluetoothUUID($0.uuid) == path.service }) {
        group.rejectPending(PeripheralOperationError.invalidated, on: self)
      }
      let error = PeripheralOperationError.invalidated
      invalidateServices(invalidated, error: error, packetError: error)
      for group in notificationGroups.values { group.recoverIfInvalidated(on: self) }
      delegate?.peripheral?(cbPeripheral, didModifyServices: invalidated)
    case .rssi(let value, let error):
      if let error {
        complete(rssiReads, for: self, with: .failure(error))
      }
      else {
        _rssi.send(value)
        signals.send(RSSIReading(session: session, dBm: value))
        complete(rssiReads, for: self, with: .success(value))
      }
      delegate?.peripheral?(cbPeripheral, didReadRSSI: NSNumber(value: value), error: error)
    case .services(let services, let error):
      discoveredServices(services, error: error)
      delegate?.peripheral?(cbPeripheral, didDiscoverServices: error)
    case .includedServices(let service, let services, let error):
      discoveredIncludedServices(services, for: service, error: error)
      delegate?.peripheral?(cbPeripheral, didDiscoverIncludedServicesFor: service, error: error)
    case .characteristics(let service, let characteristics, let error):
      discoveredCharacteristics(characteristics, for: service, error: error)
      delegate?.peripheral?(cbPeripheral, didDiscoverCharacteristicsFor: service, error: error)
    case .value(let raw, let value, let notifying, let error):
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
      let publication = publication(for: raw)
      // A callback can arrive before discovery, or after the handle was
      // registered but before the waiting notification group resumes.
      if notifying, publication?.handle.notificationGroup == nil,
        publication?.handle.inheritedNotifications != false,
        let group = restorationGroup(for: raw),
        !reads.hasPending(for: raw), !notificationChanges.hasPending(for: raw)
      {
        group.stage(result, from: raw, on: self)
      }
      if let publication {
        publication.update(result: result)
        publication.handle.notificationGroup?.accept(result, on: self)
        complete(reads, for: raw, with: result)
      }
      delegate?.peripheral?(cbPeripheral, didUpdateValueFor: raw, error: error)
    case .write(let raw, let error):
      if let publication = publication(for: raw) {
        let characteristic = publication.handle
        publication.update(writeError: error)
        complete(writes, for: characteristic.characteristic, with: error.map(Result.failure) ?? .success(()))
      }
      delegate?.peripheral?(cbPeripheral, didWriteValueFor: raw, error: error)
    case .notificationState(let raw, let enabled, let error):
      if !enabled || error != nil {
        restorationGroup(for: raw)?.rejectPending(error ?? Peripheral.NotificationError.stopped, on: self)
      }
      if let publication = publication(for: raw) {
        let characteristic = publication.handle
        publication.update(isNotifying: enabled, error: error)
        let inherited = characteristic.inheritedNotifications
        // Remember the result at the callback, even if the caller cancelled.
        // A duplicate captured before the request cannot confirm a recovery.
        let issued = notificationChanges.hasIssued(for: raw, before: callbackSequence)
        if !enabled {
          characteristic.inheritedNotifications = false
          characteristic.notificationFailure = nil
        }
        else if let error {
          characteristic.notificationFailure = error
        }
        else if issued {
          if characteristic.requestedNotifications {
            characteristic.notificationFailure = nil
            characteristic.inheritedNotifications = false
          }
          else {
            characteristic.notificationFailure = NotificationError.disableRejected
          }
        }
        // A manual disable of an inherited switch ends its passive readers too.
        let failure = error ?? characteristic.notificationFailure
        if inherited || !notificationChanges.hasPending(for: raw), !enabled || failure != nil {
          characteristic.notificationGroup?.unexpectedChange(failure, on: self)
        }
        // Subscription changes made through a raw delegate can also arrive
        // during a read. No later value can identify which operation sent it.
        if enabled && reads.hasPending(for: characteristic.characteristic) {
          let key = ObjectIdentifier(characteristic.characteristic)
          ambiguousReads.insert(key)
          reads.fail(for: key, error: PeripheralOperationError.readWhileNotifying)
        }
        complete(
          notificationChanges,
          for: characteristic.characteristic,
          with: error.map(Result.failure) ?? .success(enabled)
        )
      }
      delegate?.peripheral?(cbPeripheral, didUpdateNotificationStateFor: raw, error: error)
    case .descriptors(let characteristic, let descriptors, let error):
      discoveredDescriptors(descriptors?.map(\.descriptor), for: characteristic, error: error)
      delegate?.peripheral?(cbPeripheral, didDiscoverDescriptorsFor: characteristic, error: error)
    case .descriptorValue(let handle, let value, let error):
      updatedDescriptor(handle.descriptor, result: value)
      delegate?.peripheral?(cbPeripheral, didUpdateValueFor: handle.descriptor, error: error)
    case .descriptorWrite(let handle, let error):
      wroteDescriptor(handle.descriptor, error: error)
      delegate?.peripheral?(cbPeripheral, didWriteValueFor: handle.descriptor, error: error)
    case .ready:
      delegate?.peripheralIsReady?(toSendWriteWithoutResponse: cbPeripheral)
    case .opened(let channel, let error):
      openedChannel(channel, error: error)
      delegate?.peripheral?(cbPeripheral, didOpen: channel, error: error)
    }
  }
}
