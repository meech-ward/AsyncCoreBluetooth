@preconcurrency import CoreBluetoothMock
import Testing

@testable import AsyncCoreBluetooth

/// A fresh connection for one test. Keep the central and its spec alive for the test.
struct TestConnection {
  let delegate: MockPeripheral.Delegate
  let spec: CBMPeripheralSpec
  let central: CentralManager
  let device: Peripheral
  let service: Service
  let characteristic: Characteristic

  init() async throws {
    let delegate = MockPeripheral.Delegate()
    let spec = MockPeripheral.makeDevice(delegate: delegate, isKnown: true)
    await simulatePeripherals([spec])
    let central = CentralManager(forceMock: true)
    _ = await central.start().first(where: { $0 == .poweredOn })
    let devices = await central.retrievePeripherals(withIdentifiers: [spec.identifier])
    let device = try #require(devices.first)
    _ = await central.connect(device).first(where: { $0 == .connected })
    let service = try await device.discoverService(MockPeripheral.UUIDs.Device.service)
    let characteristic = try await device.discoverCharacteristic(
      MockPeripheral.UUIDs.Device.characteristic,
      for: service
    )
    self.delegate = delegate
    self.spec = spec
    self.central = central
    self.device = device
    self.service = service
    self.characteristic = characteristic
  }
}
