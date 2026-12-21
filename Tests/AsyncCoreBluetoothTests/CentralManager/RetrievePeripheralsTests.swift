import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Foundation
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  @Suite struct RetrievePeripheralsTests {
    let manager = CentralManager(forceMock: true)
    let first = MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate(), isKnown: true)
    let second = MockPeripheral.makeDevice(delegate: SharedConnectionDelegate(), isKnown: true)
    let unknown = MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate())

    init() async throws {
      await simulatePeripherals([first, second, unknown])
      try await requirePoweredOn(manager)
    }

    @Test("Retrieval returns known peripherals and omits unknown identifiers")
    func testReturnsThePeripherals() async throws {
      let devices = await manager.retrievePeripherals(withIdentifiers: [first.identifier, UUID(), second.identifier])
      var ids = Set<UUID>()
      for device in devices { ids.insert(await device.identifier) }
      #expect(ids == [first.identifier, second.identifier])
      #expect(await manager.retrievePeripheral(withIdentifier: UUID()) == nil)
    }

    @Test("Concurrent retrieval keeps the same live handle")
    func testReturnsSamePeripheralsEachTime() async throws {
      let manager = self.manager
      let id = first.identifier
      async let one = manager.retrievePeripheral(withIdentifier: id)
      async let two = manager.retrievePeripheral(withIdentifier: id)
      let pair = await (one, two)
      let firstDevice = try #require(pair.0)
      #expect(firstDevice === pair.1)
      #expect(await manager.retrievePeripheral(withIdentifier: id) === firstDevice)
    }

    @Test("Scanning, retrieving by identifier, and retrieving connected devices preserve identity")
    func testReturnsSamePeripheralsFromScanningAndConnecting() async throws {
      let service = MockPeripheral.UUIDs.Device.service
      let stream = try await manager.scanForPeripheralsStream(withServices: [service])
      let device = try #require(await stream.first { await $0.identifier == unknown.identifier })
      await manager.stopScan()
      try #require(await manager.connect(device).first { $0 == .connected } == .connected)
      #expect(await manager.retrievePeripheral(withIdentifier: unknown.identifier) === device)
      try await device.discoverServices(nil)
      let connected = await manager.retrieveConnectedPeripherals(withServices: [service])
      #expect(connected.contains { $0 === device })
    }

    @Test("A device connected by another app can connect and disconnect locally")
    func connectSystemConnectedDevice() async throws {
      await MainActor.run { [second] in second.simulateConnection() }
      let service = MockPeripheral.UUIDs.Device.service
      let devices = await manager.retrieveConnectedPeripherals(withServices: [service])
      var byID = [UUID: Peripheral]()
      for item in devices { byID[await item.identifier] = item }
      let device = try #require(byID[second.identifier])
      #expect(await device.connectionState.current == .disconnected(nil))

      let states = await manager.connect(device)
      try #require(await device.withCBPeripheral { $0.state != .disconnected })
      try #require(await states.first { $0 == .connected } == .connected)
      #expect(await manager.retrievePeripheral(withIdentifier: second.identifier) === device)
      try await device.discoverService(service)

      let cancellation = await manager.cancelPeripheralConnection(device)
      #expect(await cancellation.first { $0 == .disconnected(nil) } == .disconnected(nil))
      #expect(second.isConnected)
    }

    @Test("Two managers use independent handles and reject foreign connections")
    func identitiesAreManagerScoped() async throws {
      let other = CentralManager(forceMock: true)
      try await requirePoweredOn(other)
      let a = try #require(await manager.retrievePeripheral(withIdentifier: first.identifier))
      let b = try #require(await other.retrievePeripheral(withIdentifier: first.identifier))
      #expect(a !== b)
      var rejected = await other.connect(a).makeAsyncIterator()
      #expect(await rejected.next() == .failedToConnect(CBMError(.unknownDevice)))
      #expect(await rejected.next() == nil)
      try #require(await manager.connect(a).first { $0 == .connected } == .connected)
      #expect(await b.connectionState.current == .disconnected(nil))
      #expect(await a.connectionState.current == .connected)
    }

    @Test("Reset invalidates previously issued handles")
    func resetInvalidatesHandles() async throws {
      let original = try #require(await manager.retrievePeripheral(withIdentifier: first.identifier))
      let states = await manager.bleState.stream
      await MainActor.run { CBMCentralManagerMock.simulateInitialState(.resetting) }
      try #require(await states.first { $0 == .resetting } == .resetting)
      await MainActor.run { CBMCentralManagerMock.simulatePowerOn() }
      try await requirePoweredOn(manager)
      let replacement = try #require(await manager.retrievePeripheral(withIdentifier: first.identifier))
      #expect(original !== replacement)
      var rejected = await manager.connect(original).makeAsyncIterator()
      #expect(await rejected.next() == .failedToConnect(CBMError(.unknownDevice)))
      #expect(await replacement.connectionState.current == .disconnected(nil))
    }
  }
}

private struct SharedConnectionDelegate: CBMPeripheralSpecDelegate {
  // The mock's default implementation asserts that no other app is connected.
  func peripheral(_ peripheral: CBMPeripheralSpec, didDisconnect error: Error?) {}
}
