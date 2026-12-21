import CoreBluetoothMock
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  struct DescriptorTests {
    @Test("Raw delegate callbacks preserve order, descriptor identity and errors")
    func delegateForwarding() async throws {
      let connection = try await TestConnection()
      await connection.device.checkRawCallbacks()
    }
  }
}

private extension Peripheral {
  func checkRawCallbacks() {
    guard let service = cbPeripheral.services?.first,
      let characteristic = service.characteristics?.first,
      let adapter = cbPeripheral.delegate
    else {
      Issue.record("Missing mock attributes or delegate")
      return
    }
    let descriptor = CBMDescriptorMock(type: MockPeripheral.UUIDs.Device.descriptor)
    let observer = Observer(descriptor: descriptor)
    delegate = observer
    defer { delegate = nil }

    adapter.peripheral(cbPeripheral, didDiscoverIncludedServicesFor: service, error: nil)
    adapter.peripheral(cbPeripheral, didDiscoverDescriptorsFor: characteristic, error: nil)
    adapter.peripheral(cbPeripheral, didUpdateValueFor: descriptor, error: nil)
    adapter.peripheral(cbPeripheral, didWriteValueFor: descriptor, error: Failure.denied)
    adapter.peripheral(cbPeripheral, didOpen: nil, error: Failure.denied)
    flushCallbacks()
    #expect(observer.callbacks == [.included, .descriptors, .read, .write, .channel])
  }
}

private enum Failure: Error { case denied }

private final class Observer: CBMPeripheralDelegate {
  enum Callback { case included, descriptors, read, write, channel }
  var callbacks: [Callback] = []
  let descriptor: CBMDescriptor

  init(descriptor: CBMDescriptor) {
    self.descriptor = descriptor
  }

  func peripheral(_ peripheral: CBMPeripheral, didDiscoverIncludedServicesFor service: CBMService, error: Error?) {
    callbacks.append(.included)
  }

  func peripheral(_ peripheral: CBMPeripheral, didDiscoverDescriptorsFor characteristic: CBMCharacteristic, error: Error?) {
    callbacks.append(.descriptors)
  }

  func peripheral(_ peripheral: CBMPeripheral, didUpdateValueFor descriptor: CBMDescriptor, error: Error?) {
    #expect(descriptor === self.descriptor)
    #expect(error == nil)
    callbacks.append(.read)
  }

  func peripheral(_ peripheral: CBMPeripheral, didWriteValueFor descriptor: CBMDescriptor, error: Error?) {
    #expect(descriptor === self.descriptor)
    #expect(error as? Failure == .denied)
    callbacks.append(.write)
  }

  func peripheral(_ peripheral: CBMPeripheral, didOpen channel: CBML2CAPChannel?, error: Error?) {
    #expect(channel == nil)
    #expect(error as? Failure == .denied)
    callbacks.append(.channel)
  }
}
