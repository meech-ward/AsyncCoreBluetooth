import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Foundation
import Testing

import AsyncCoreBluetooth

extension BluetoothTests {
  @Test("Discovering a sibling keeps the first characteristic subscribed and usable")
  @MainActor
  static func siblingDiscoveryPreservesNotifications() async throws {
    let rate = CBUUID(string: "180D")
    let measurement = CBMCharacteristicMock(type: CBUUID(string: "2A37"), properties: [.read, .notify])
    let control = CBMCharacteristicMock(type: CBUUID(string: "2A39"), properties: [.writeWithoutResponse])
    let service = CBMServiceMock(type: rate, primary: true, characteristics: [measurement, control])
    let delegate = MockPeripheral.Delegate()
    let spec = CBMPeripheralSpec.simulatePeripheral(proximity: .near)
      .advertising(advertisementData: [
        CBMAdvertisementDataServiceUUIDsKey: [rate],
        CBMAdvertisementDataIsConnectable: true as NSNumber,
      ], withInterval: 0.1)
      .connectable(name: "Heart rate", services: [service], delegate: delegate, connectionInterval: 0.01, mtu: 23)
      .allowForRetrieval().build()
    simulatePeripherals([spec])
    let central = CentralManager(forceMock: true)
    defer { withExtendedLifetime((delegate, central)) {} }
    _ = await central.start().first(where: { @Sendable in $0 == .poweredOn })
    let retrieved = await central.retrievePeripheral(withIdentifier: spec.identifier)
    let device = try #require(retrieved)
    _ = await central.connect(device).first(where: { @Sendable in $0 == .connected })

    // Issue #6. Two separate discoveries used to orphan the first handle.
    let heart = try await device.discoverService(rate)
    let saved = try await device.discoverCharacteristic(measurement.uuid, for: heart)
    _ = try await device.discoverCharacteristic(control.uuid, for: heart)
    let fields = heart.characteristics.current
    try #require(fields?.contains(where: { $0 === saved }) == true)

    _ = try await device.setNotifyValue(true, for: saved)
    try #require(saved.isNotifying.current)
    let readings = saved.value.stream
    let sample = Data([0, 82])
    spec.simulateValueUpdate(sample, for: measurement)
    let first = await readings.first(where: { @Sendable _ in true })
    #expect(first == sample)
    let enabled = try await device.setNotifyValue(false, for: saved)
    #expect(!enabled)
    #expect(!(saved.isNotifying.current))
  }
}
