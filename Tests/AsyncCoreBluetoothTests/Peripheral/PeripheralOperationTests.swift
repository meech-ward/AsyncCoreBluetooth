import CoreBluetooth
import Testing

@testable import AsyncCoreBluetooth
@testable import CoreBluetoothMock

private enum DeviceError: Error, Equatable {
  case rejected
  case missingCommand
}

/// Accessed only on the peripheral executor. Commands are recorded synchronously.
/// The test decides exactly when to release a response, and in which order.
private final class ControlledDevice: CBMPeripheral {
  let identifier = UUID()
  weak var delegate: CBMPeripheralDelegate?
  var oldDelegate: CBMPeripheralDelegate?
  var name: String? = "Peripheral"
  var state = CBMPeripheralState.connected
  var services: [CBMService]?
  var canSendWriteWithoutResponse = false
  let ancsAuthorized = false
  var pauseDiscovery = false
  var reads: [CBMCharacteristic] = []
  var acknowledgedWrites: [CBMCharacteristic] = []
  var commands: [Data] = []
  var subscriptions: [Bool] = []

  init() {
    // Both services have the same UUID. Their three characteristics share a UUID too.
    let uuid = CBUUID(string: "180F")
    services = [2, 1].map { count in
      let characteristics = (0..<count).map { _ in
        CBMCharacteristicMock(type: CBUUID(string: "2A19"), properties: [.read, .write, .writeWithoutResponse, .notify])
      }
      return CBMServiceMock(type: uuid, primary: true, characteristics: characteristics)
    }
  }

  func discoverServices(_ serviceUUIDs: [CBMUUID]?) {
    if !pauseDiscovery { delegate?.peripheral(self, didDiscoverServices: nil) }
  }

  func discoverCharacteristics(_ characteristicUUIDs: [CBMUUID]?, for service: CBMService) {
    if !pauseDiscovery { delegate?.peripheral(self, didDiscoverCharacteristicsFor: service, error: nil) }
  }

  func readValue(for characteristic: CBMCharacteristic) {
    reads.append(characteristic)
  }

  func emit(_ data: Data?, on raw: CBMCharacteristic, error: Error? = nil) {
    raw.value = data
    delegate?.peripheral(self, didUpdateValueFor: raw, error: error)
  }

  func setNotifyValue(_ enabled: Bool, for characteristic: CBMCharacteristic) {
    subscriptions.append(enabled)
  }

  func notify(_ enabled: Bool, on raw: CBMCharacteristic, error: Error? = nil) {
    raw.isNotifying = enabled
    delegate?.peripheral(self, didUpdateNotificationStateFor: raw, error: error)
  }

  func maximumWriteValueLength(for type: CBMCharacteristicWriteType) -> Int {
    type == .withResponse ? 16 : 4
  }

  func writeValue(_ data: Data, for characteristic: CBMCharacteristic, type: CBMCharacteristicWriteType) {
    if type == .withResponse {
      acknowledgedWrites.append(characteristic)
    }
    else {
      #expect(canSendWriteWithoutResponse)
      canSendWriteWithoutResponse = false
      commands.append(data)
    }
  }

  func ready() {
    canSendWriteWithoutResponse = true
    delegate?.peripheralIsReady(toSendWriteWithoutResponse: self)
  }

  func readRSSI() {}
  func discoverIncludedServices(_ includedServiceUUIDs: [CBMUUID]?, for service: CBMService) {}
  func discoverDescriptors(for characteristic: CBMCharacteristic) {}
  func readValue(for descriptor: CBMDescriptor) {}
  func writeValue(_ data: Data, for descriptor: CBMDescriptor) {}
  #if !os(macOS)
    func openL2CAPChannel(_ psm: CBML2CAPPSM) {}
  #endif
}

extension Peripheral {
  fileprivate func drive<Value: Sendable>(_ action: @Sendable (ControlledDevice) -> Value) -> Value {
    action(cbPeripheral as! ControlledDevice)
  }

  fileprivate func emitAndDisconnect(_ data: Data, on raw: CBMCharacteristic) {
    drive { $0.emit(data, on: raw) }
    setConnectionState(.disconnected(nil))
  }

  fileprivate func waitForRequests(_ count: Int, withoutResponse: Int = 0) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while cancellations.count != count || pendingWrites.count != withoutResponse {
      guard ContinuousClock.now < deadline else { throw DeviceError.missingCommand }
      await Task.yield()
    }
  }
}

private struct Fixture {
  let peripheral: Peripheral
  let firstService: Service
  let secondService: Service
  let first: Characteristic
  let second: Characteristic
  let sibling: Characteristic

  init(onMain: Bool = false) async throws {
    let executor = BluetoothExecutor(label: "PeripheralOperationTests", target: onMain ? .main : nil)
    let peripheral = Peripheral(cbPeripheral: ControlledDevice(), executor: executor)
    self.peripheral = peripheral
    let services = try await peripheral.discoverServiceInstances(nil)
    firstService = try #require(services.first)
    secondService = try #require(services.last)
    let instances = try await peripheral.discoverCharacteristicInstances(nil, for: firstService)
    first = try #require(instances.first)
    second = try #require(instances.last)
    let others = try await peripheral.discoverCharacteristicInstances(nil, for: secondService)
    sibling = try #require(others.first)
    #expect(services.count == 2)
    #expect(instances.count == 2)
    #expect(others.count == 1)
  }
}

extension BluetoothTests {
  @Suite struct PeripheralOperationTests {
    @Test("Callbacks preserve the complete payload sequence and repeated values", arguments: [true, false])
    func burst(onMain: Bool) async throws {
      let fixture = try await Fixture(onMain: onMain)
      let peripheral = fixture.peripheral
      let raw = await fixture.first.characteristic
      let expected = (0..<200).map { Data([UInt8(($0 / 2) % 9)]) } + [Data(), Data([7])]
      let values = await fixture.first.value.stream
      await peripheral.drive { device in
        for data in expected { device.emit(data, on: raw) }
        device.emit(nil, on: raw)
        raw.value = Data([99])
      }
      await peripheral.flushCallbacks()
      #expect(await fixture.first.value.current == expected.last)
      #expect(await fixture.first.error.current as? AsyncCoreBluetoothError == .unexpectedNilData)
      await peripheral.setConnectionState(.disconnected(nil))
      var received: [Data] = []
      for await value in values.prefix(expected.count) { received.append(value) }
      #expect(received == expected)
    }

    @Test("Notifications from either sibling cannot satisfy a rejected read", arguments: [true, false])
    func rejectedRead(acrossServices: Bool) async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let destination = fixture.first
      let source = acrossServices ? fixture.sibling : fixture.second
      let sourceRaw = await source.characteristic
      let destinationRaw = await destination.characteristic
      let read = Task { try await peripheral.readValue(for: destination) }
      try await peripheral.waitForRequests(1)
      await peripheral.drive { device in
        device.notify(true, on: sourceRaw)
        device.emit(Data([1, 2]), on: sourceRaw)
        device.emit(Data([3]), on: destinationRaw, error: DeviceError.rejected)
      }
      await #expect(throws: DeviceError.rejected) { try await read.value }
      #expect(await source.value.current == Data([1, 2]))
      #expect(await destination.value.current == nil)
      #expect(await destination.error.current as? DeviceError == .rejected)
    }

    @Test("Read and subscribe never overlap on the same instance")
    func ambiguousRead() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let characteristic = fixture.first
      let raw = await characteristic.characteristic
      let read = Task { try await peripheral.readValue(for: characteristic) }
      try await peripheral.waitForRequests(1)
      await #expect(throws: PeripheralOperationError.readInProgress) {
        try await peripheral.setNotifyValue(true, for: characteristic)
      }
      await peripheral.drive { $0.emit(Data(), on: raw) }
      #expect(try await read.value.isEmpty)

      let subscribe = Task { try await peripheral.setNotifyValue(true, for: characteristic) }
      try await peripheral.waitForRequests(1)
      await #expect(throws: PeripheralOperationError.notificationChangeInProgress) {
        try await peripheral.readValue(for: characteristic)
      }
      await #expect(throws: PeripheralOperationError.notificationChangeInProgress) {
        try await peripheral.setNotifyValue(false, for: characteristic)
      }
      await peripheral.drive { $0.notify(true, on: raw) }
      #expect(try await subscribe.value)
      await #expect(throws: PeripheralOperationError.readWhileNotifying) {
        try await peripheral.readValue(for: characteristic)
      }
      let disable = Task { try await peripheral.setNotifyValue(false, for: characteristic) }
      try await peripheral.waitForRequests(1)
      await peripheral.drive { $0.notify(false, on: raw) }
      #expect(try await disable.value == false)
      #expect(try await peripheral.setNotifyValue(false, for: characteristic) == false)
      #expect(await peripheral.drive { $0.subscriptions } == [true, false])
      #expect(await peripheral.drive { $0.reads.count } == 1)
    }

    @Test("A device switching to notifications during a read cannot complete that read with a packet")
    func unsolicitedSubscription() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let raw = await fixture.first.characteristic
      let read = Task { try await peripheral.readValue(for: fixture.first) }
      try await peripheral.waitForRequests(1)
      await peripheral.drive { device in
        device.notify(true, on: raw)
        device.emit(Data([8]), on: raw)
      }
      await #expect(throws: PeripheralOperationError.readWhileNotifying) { try await read.value }
      #expect(await fixture.first.value.current == Data([8]))
      await peripheral.drive { $0.notify(false, on: raw) }
      await #expect(throws: PeripheralOperationError.ambiguousRead) {
        try await peripheral.readValue(for: fixture.first)
      }
      await peripheral.drive { $0.emit(Data([1]), on: raw) }
      #expect(await peripheral.drive { $0.reads.count } == 1)
    }

    @Test("Cancelled and duplicate replies cannot complete the next request")
    func cancellation() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let characteristic = fixture.first
      let raw = await characteristic.characteristic
      let issued = Task { try await peripheral.readValue(for: characteristic) }
      try await peripheral.waitForRequests(1)
      let queued = Task { try await peripheral.readValue(for: characteristic) }
      try await peripheral.waitForRequests(2)
      queued.cancel()
      issued.cancel()
      await #expect(throws: CancellationError.self) { try await queued.value }
      await #expect(throws: CancellationError.self) { try await issued.value }
      let retry = Task { try await peripheral.readValue(for: characteristic) }
      try await peripheral.waitForRequests(1)
      #expect(await peripheral.drive { $0.reads.count } == 1)
      await peripheral.drive { device in
        device.emit(Data([1]), on: raw)
        device.emit(Data([1]), on: raw)
      }
      await peripheral.flushCallbacks()
      #expect(await peripheral.drive { $0.reads.count } == 2)
      await peripheral.drive { $0.emit(Data([2]), on: raw) }
      #expect(try await retry.value == Data([2]))
    }

    @Test("Acknowledgements and native errors go to the matching writes")
    func acknowledgements() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let firstRaw = await fixture.first.characteristic
      let siblingRaw = await fixture.sibling.characteristic
      let first = Task {
        try await peripheral.writeValueWithResponse(Data(repeating: 1, count: 16), for: fixture.first)
      }
      try await peripheral.waitForRequests(1)
      let second = Task { try await peripheral.writeValueWithResponse(Data([2]), for: fixture.sibling) }
      try await peripheral.waitForRequests(2)
      await peripheral.drive { device in
        device.delegate?.peripheral(device, didWriteValueFor: siblingRaw, error: DeviceError.rejected)
        device.delegate?.peripheral(device, didWriteValueFor: firstRaw, error: nil)
      }
      try await first.value
      await #expect(throws: DeviceError.rejected) { try await second.value }
      #expect(await fixture.sibling.error.current as? DeviceError == .rejected)
      #expect(await fixture.first.error.current == nil)
      await #expect(throws: PeripheralOperationError.writeTooLong(maximum: 16)) {
        try await peripheral.writeValueWithResponse(Data(repeating: 0, count: 17), for: fixture.first)
      }
      #expect(await peripheral.drive { $0.acknowledgedWrites.count } == 2)
    }

    @Test("The write limit matches the requested mode and already counts payload bytes")
    func writeLimits() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let characteristic = fixture.first
      #expect(await peripheral.maximumWriteValueLength(for: .withResponse) == 16)
      let limit = await peripheral.maximumWriteValueLength(for: .withoutResponse)
      try #require(limit == 4)
      let data = Data(repeating: 0xAA, count: limit)
      await peripheral.drive { $0.ready() }
      await peripheral.writeValueWithoutResponse(data + Data([0]), for: characteristic)
      #expect(await characteristic.error.current as? PeripheralOperationError == .writeTooLong(maximum: limit))
      #expect(await peripheral.drive { $0.commands.isEmpty })
      await peripheral.writeValueWithoutResponse(data, for: characteristic)
      #expect(await peripheral.drive { $0.commands } == [data])
      #expect(await characteristic.error.current == nil)
    }

    @Test("A mismatched write cannot change another peripheral's state")
    func foreignCommand() async throws {
      let sender = try await Fixture()
      let other = try await Fixture()
      await sender.peripheral.drive { $0.ready() }
      await sender.peripheral.writeValueWithoutResponse(Data([1]), for: other.first)
      #expect(await sender.peripheral.drive { $0.commands.isEmpty })
      #expect(await other.first.error.current == nil)
    }

    @Test("Commands wait for transmit capacity in order and report a full queue")
    func writeCapacity() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      await peripheral.writeValueWithoutResponse(Data([1]), for: fixture.first)
      await peripheral.writeValueWithoutResponse(Data([2]), for: fixture.sibling)
      #expect(await peripheral.drive { $0.commands.isEmpty })
      await peripheral.drive { $0.ready() }
      await peripheral.flushCallbacks()
      #expect(await peripheral.drive { $0.commands } == [Data([1])])
      await peripheral.drive { $0.ready() }
      await peripheral.flushCallbacks()
      #expect(await peripheral.drive { $0.commands } == [Data([1]), Data([2])])
      for _ in 0..<256 { await peripheral.writeValueWithoutResponse(Data(), for: fixture.first) }
      #expect(await fixture.first.error.current == nil)
      await peripheral.writeValueWithoutResponse(Data(), for: fixture.first)
      #expect(await fixture.first.error.current as? PeripheralOperationError == .writeQueueFull)
    }

    @Test("RSSI failures preserve the last reading and forward the device error")
    func failedRSSI() async throws {
      let peripheral = try await Fixture().peripheral
      let reading = Task { try await peripheral.readRSSI() }
      try await peripheral.waitForRequests(1)
      await peripheral.drive { $0.delegate?.peripheral($0, didReadRSSI: -52, error: nil) }
      #expect(try await reading.value == -52)
      let failed = Task { try await peripheral.readRSSI() }
      try await peripheral.waitForRequests(1)
      await peripheral.drive { $0.delegate?.peripheral($0, didReadRSSI: 0, error: DeviceError.rejected) }
      await #expect(throws: DeviceError.rejected) { try await failed.value }
      #expect(await peripheral.rssi.current == -52)
    }

    @Test("Invalidation ends only the matching service and its operations")
    func selectiveInvalidation() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let rawService = await fixture.firstService.service
      let oldRaw = await fixture.first.characteristic
      let siblingRaw = await fixture.sibling.characteristic
      let removed = Task { try await peripheral.readValue(for: fixture.first) }
      let valid = Task { try await peripheral.readValue(for: fixture.sibling) }
      await peripheral.writeValueWithoutResponse(Data([2]), for: fixture.first)
      try await peripheral.waitForRequests(2, withoutResponse: 1)
      await peripheral.drive { device in
        device.delegate?.peripheral(device, didModifyServices: [rawService])
        device.emit(Data([3]), on: oldRaw)
        device.emit(Data([4]), on: siblingRaw)
      }
      await #expect(throws: PeripheralOperationError.invalidated) { try await removed.value }
      #expect(await peripheral.pendingWrites.isEmpty)
      #expect(try await valid.value == Data([4]))
      #expect(!fixture.firstService.isValid)
      #expect(!fixture.second.isValid)
      #expect(fixture.secondService.isValid)
      #expect(await fixture.first.value.current == nil)
      #expect(await peripheral.services.current?.first === fixture.secondService)
      await #expect(throws: PeripheralOperationError.invalidated) { try await peripheral.readValue(for: fixture.first) }
      await #expect(throws: PeripheralOperationError.invalidated) {
        try await peripheral.discoverCharacteristics(nil, for: fixture.firstService)
      }
    }

    @Test("A delayed discovery cannot revive an invalidated service")
    func staleDiscovery() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let raw = await fixture.firstService.service
      await peripheral.drive { device in
        device.pauseDiscovery = true
      }
      let discovery = Task { try await peripheral.discoverServiceInstances(nil) }
      try await peripheral.waitForRequests(1)
      await peripheral.drive { device in
        device.delegate?.peripheral(device, didModifyServices: [raw])
        device.delegate?.peripheral(device, didDiscoverServices: nil)
      }
      let remaining = try await discovery.value
      #expect(remaining.count == 1)
      #expect(remaining.first === fixture.secondService)
      #expect(!fixture.firstService.isValid)
    }

    @Test("Disconnect fails all queues and old callbacks cannot cross into a reused session")
    func disconnectAndReconnect() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      await peripheral.drive { device in
        device.oldDelegate = device.delegate
        device.pauseDiscovery = true
      }
      let services = Task { try await peripheral.discoverServices(nil) }
      let characteristics = Task { try await peripheral.discoverCharacteristics(nil, for: fixture.firstService) }
      let read = Task { try await peripheral.readValue(for: fixture.first) }
      let write = Task { try await peripheral.writeValueWithResponse(Data(), for: fixture.first) }
      let notify = Task { try await peripheral.setNotifyValue(true, for: fixture.second) }
      let rssi = Task { try await peripheral.readRSSI() }
      await peripheral.writeValueWithoutResponse(Data(), for: fixture.first)
      try await peripheral.waitForRequests(6, withoutResponse: 1)
      await peripheral.setConnectionState(.disconnected(nil))
      let disconnected = PeripheralConnectionError.disconnectedWhileWorking
      await #expect(throws: disconnected) { try await services.value }
      await #expect(throws: disconnected) { try await characteristics.value }
      await #expect(throws: disconnected) { try await read.value }
      await #expect(throws: disconnected) { try await write.value }
      await #expect(throws: disconnected) { try await notify.value }
      await #expect(throws: disconnected) { try await rssi.value }
      #expect(await peripheral.pendingWrites.isEmpty)
      #expect(await peripheral.services.current == nil)
      await #expect(throws: PeripheralOperationError.notConnected) { try await peripheral.readRSSI() }

      await peripheral.drive { $0.pauseDiscovery = false }
      await peripheral.setConnectionState(.connected)
      let service = try await peripheral.discoverService(CBUUID(string: "180F"))
      let replacement = try await peripheral.discoverCharacteristic(CBUUID(string: "2A19"), for: service)
      let raw = await replacement.characteristic
      #expect(replacement !== fixture.first)
      #expect(await fixture.first.characteristic === raw)
      await #expect(throws: PeripheralOperationError.invalidated) { try await peripheral.readValue(for: fixture.first) }
      let current = Task { try await peripheral.readValue(for: replacement) }
      try await peripheral.waitForRequests(1)
      await peripheral.drive { device in
        raw.value = Data([9])
        device.oldDelegate?.peripheral(device, didUpdateValueFor: raw, error: nil)
        device.delegate?.peripheral(ControlledDevice(), didUpdateValueFor: raw, error: nil)
        device.emit(Data([7]), on: raw)
      }
      #expect(try await current.value == Data([7]))
    }

    @Test("Disconnect preserves packets that already entered the delegate")
    func disconnectBoundary() async throws {
      let fixture = try await Fixture()
      let raw = await fixture.first.characteristic
      await fixture.peripheral.emitAndDisconnect(Data([1, 3]), on: raw)
      #expect(await fixture.first.value.current == Data([1, 3]))
      #expect(!fixture.first.isValid)
    }

    #if os(macOS) || os(iOS)
      @Test("New native adapters for the same underlying object keep the existing handles")
      func nativeRediscovery() async throws {
        let peripheral = Peripheral(cbPeripheral: ControlledDevice())
        await peripheral.drive { device in
          let service = CBMutableService(type: CBUUID(string: "180F"), primary: true)
          let characteristic = CBMutableCharacteristic(type: CBUUID(string: "2A19"), properties: .read, value: nil, permissions: .readable)
          service.characteristics = [characteristic]
          device.services = [CBMServiceNative(service, in: device)]
        }
        let service = try await peripheral.discoverService(CBUUID(string: "180F"))
        let first = try await peripheral.discoverCharacteristic(CBUUID(string: "2A19"), for: service)
        await peripheral.drive { device in
          guard let original = device.services?.first as? CBMServiceNative else {
            Issue.record("Expected a native service adapter")
            return
          }
          let fresh = CBMServiceNative(original.service, in: device)
          device.services = [fresh]
          device.delegate?.peripheral(device, didDiscoverServices: nil)
          device.delegate?.peripheral(device, didDiscoverCharacteristicsFor: fresh, error: nil)
        }
        await peripheral.flushCallbacks()
        #expect(await peripheral.services.current?.count == 1)
        #expect(await peripheral.services.current?.first === service)
        #expect(await service.characteristics.current?.first === first)
        let read = Task { try await peripheral.readValue(for: first) }
        try await peripheral.waitForRequests(1)
        await peripheral.drive { device in
          if let fresh = device.services?.first?.characteristics?.first { device.emit(Data([17]), on: fresh) }
        }
        #expect(try await read.value == Data([17]))
      }

    #endif

    @Test("Overflow ends the session and releases callers instead of losing an acknowledgement")
    func overflow() async throws {
      let fixture = try await Fixture()
      let peripheral = fixture.peripheral
      let rssi = Task { try await peripheral.readRSSI() }
      try await peripheral.waitForRequests(1)
      // Holding the serial executor prevents the consumer from draining until this burst ends.
      await peripheral.drive { device in
        for _ in 0..<4100 { device.delegate?.peripheralIsReady(toSendWriteWithoutResponse: device) }
      }
      await #expect(throws: PeripheralOperationError.callbackOverflow) { try await rssi.value }
      #expect(await fixture.first.error.current as? PeripheralOperationError == .callbackOverflow)
      #expect(!fixture.first.isValid)
      await #expect(throws: PeripheralOperationError.callbackOverflow) { try await peripheral.readRSSI() }
      // Overflow retires the session but does not drop the physical link.
      // A repeated connection callback alone cannot make the session usable.
      #expect(await peripheral.connectionState.current == .connected)
      #expect(await peripheral.services.current == nil)
      await peripheral.setConnectionState(.connected)
      await #expect(throws: PeripheralOperationError.callbackOverflow) { try await peripheral.discoverServiceInstances(nil) }
      await peripheral.setConnectionState(.disconnected(nil))
      await peripheral.setConnectionState(.connected)
      let recovered = try await peripheral.discoverServiceInstances(nil)
      #expect(recovered.count == 2)
      #expect(recovered.allSatisfy { $0.isValid && $0 !== fixture.firstService })
      #expect(!fixture.firstService.isValid)
    }

    @Test("An invalidation queued with an acknowledgement suppresses pending writes of both kinds")
    func writesAfterInvalidation() async throws {
      let fixture = try await Fixture()
      let p = fixture.peripheral
      let service = await fixture.firstService.service
      let raw = await fixture.first.characteristic
      let a = Task { try await p.writeValueWithResponse(Data([1]), for: fixture.first) }
      try await p.waitForRequests(1)
      let b = Task { try await p.writeValueWithResponse(Data([2]), for: fixture.first) }
      try await p.waitForRequests(2)
      await p.writeValueWithoutResponse(Data([3]), for: fixture.first)
      try await p.waitForRequests(2, withoutResponse: 1)
      await p.drive { device in
        device.delegate?.peripheral(device, didWriteValueFor: raw, error: nil)
        device.ready()
        device.delegate?.peripheral(device, didModifyServices: [service])
      }
      try await a.value
      await #expect(throws: PeripheralOperationError.invalidated) { try await b.value }
      let submitted = await p.drive { $0.acknowledgedWrites.count }
      #expect(submitted == 1)
      #expect(await p.pendingWrites.isEmpty)
      #expect(await p.drive { $0.commands.isEmpty })
    }

    @Test("Dropping the owner after a UI observation releases discovered attributes")
    @MainActor func releaseServices() async throws {
      weak var p: Peripheral?
      weak var s: Service?
      weak var c: Characteristic?
      do {
        let fixture = try await Fixture()
        p = fixture.peripheral
        s = fixture.firstService
        c = fixture.first
        _ = fixture.peripheral.services.observable
      }
      // Let any final main-queue observation updates run before checking ownership.
      await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
      #expect(p == nil)
      #expect(s == nil)
      #expect(c == nil)
    }
  }
}
