import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Foundation
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  @Suite struct ScanForNewPeripheralsTests {
    let manager = CentralManager(forceMock: true)
    let first = MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate(), isKnown: true)
    let second = MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate())
    let services = [MockPeripheral.UUIDs.Device.service]

    init() async throws {
      await simulatePeripherals([first, second])
      try await requirePoweredOn(manager)
    }

    @Test("Service-filtered scanning returns both unique devices")
    func testScanReturnsDevices() async throws {
      var devices = try await manager.scanForPeripheralsStream(withServices: services).makeAsyncIterator()
      let a = try #require(await devices.next())
      let b = try #require(await devices.next())
      let found = await [a.identifier, b.identifier]
      #expect(Set(found) == [first.identifier, second.identifier])
      await manager.stopScan()
      #expect(await devices.next() == nil)
      var scanned = [UUID]()
      for device in await manager.peripheralsScanned.current { scanned.append(await device.identifier) }
      #expect(scanned == found)
    }

    @Test("Scan options enable repeated results while the device list stays unique")
    func duplicateAdvertisements() async throws {
      let stream = try await manager.scanForPeripheralsStream(
        withServices: services,
        options: [CBMCentralManagerScanOptionAllowDuplicatesKey: true]
      )
      var devices = stream.makeAsyncIterator()
      let a = try #require(await devices.next())
      let b = try #require(await devices.next())
      let c = try #require(await devices.next())
      #expect(a === c || b === c)
      #expect(await manager.peripheralsScanned.current.count == 2)
      await manager.stopScan()
    }

    @Test("A concurrent scan fails with alreadyScanning")
    func testScanThrowsWhenCalledMultipleTimes() async throws {
      let manager = self.manager
      let services = self.services
      let started = try await withThrowingTaskGroup(of: Bool.self) { group in
        for _ in 0..<2 {
          group.addTask {
            do {
              try await manager.scanForPeripherals(withServices: services)
              return true
            }
            catch CentralManagerError.alreadyScanning {
              return false
            }
          }
        }
        var count = 0
        for try await success in group where success { count += 1 }
        return count
      }
      #expect(started == 1)
      await manager.stopScan()
    }

    @Test("A powered-off scan fails and leaves scanning inactive")
    func testScanThrowsWhenDeviceNotPoweredOn() async throws {
      await MainActor.run { CBMCentralManagerMock.simulatePowerOff() }
      await #expect(throws: CentralManagerError.notPoweredOn) {
        try await manager.scanForPeripherals(withServices: services)
      }
      #expect(await manager.isScanning.current == false)
    }

    @Test("Cancelling a waiting task stops the scan even if the stream is retained")
    func testScanEndsWhenTaskIsCanceled() async throws {
      let devices = try await manager.scanForPeripheralsStream(withServices: [UUID()])
      let stopped = await manager.isScanning.stream
      let consumer = Task { await devices.first { _ in true } }
      consumer.cancel()
      #expect(await consumer.value == nil)
      #expect(await stopped.first { !$0 } == false)
      #expect(await manager.centralManager.isScanning == false)
      withExtendedLifetime(devices) {}
    }

    @Test("An already cancelled task cannot start a scan")
    func cancellationBeforeStart() async throws {
      let manager = self.manager
      let operation = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await manager.scanForPeripheralsStream(withServices: nil)
      }
      await #expect(throws: CancellationError.self) { _ = try await operation.value }
      #expect(await manager.isScanning.current == false)
      #expect(await manager.centralManager.isScanning == false)
    }

    @Test("Dropping a temporary stream stops its scan")
    func breakTemporaryLoop() async throws {
      for await _ in try await manager.scanForPeripheralsStream(withServices: services) {
        #expect(await manager.isScanning.current)
        #expect(await manager.centralManager.isScanning)
        break
      }
      #expect(await manager.isScanning.stream.first { !$0 } == false)
      #expect(await manager.centralManager.isScanning == false)
    }

    @Test("Stopping immediately finishes a retained stream and permits a new scan")
    func immediateStopAndRestart() async throws {
      for _ in 0..<16 {
        var devices = try await manager.scanForPeripheralsStream(withServices: [UUID()]).makeAsyncIterator()
        #expect(await manager.centralManager.isScanning)
        await manager.stopScan()
        #expect(await devices.next() == nil)
        #expect(await manager.isScanning.current == false)
        #expect(await manager.centralManager.isScanning == false)
      }
    }

    @Test("Power loss finishes a pending scan and permits scanning after power on")
    func powerLossFinishesScan() async throws {
      var devices = try await manager.scanForPeripheralsStream(withServices: [UUID()]).makeAsyncIterator()
      await MainActor.run { CBMCentralManagerMock.simulatePowerOff() }
      #expect(await devices.next() == nil)
      #expect(await manager.isScanning.current == false)
      await MainActor.run { CBMCentralManagerMock.simulatePowerOn() }
      try await requirePoweredOn(manager)
      try await manager.scanForPeripherals(withServices: [UUID()])
      #expect(await manager.centralManager.isScanning)
      await manager.stopScan()
    }

    @Test("Queued discoveries and cancellation from a stopped scan cannot affect its successor")
    func oldScanCallbacks() async throws {
      let (devices, callbacks) = try await replaceScan(manager, id: first.identifier)
      var iterator = callbacks.makeAsyncIterator()
      #expect(await iterator.next() == "new scan")
      #expect(await manager.peripheralsScanned.current.isEmpty)
      #expect(await manager.centralManager.isScanning)
      await manager.stopScan()
      var next = devices.makeAsyncIterator()
      #expect(await next.next() == nil)
    }
  }
}

// Hold the manager's executor for one uninterrupted turn. A queued delegate
// callback must cross the stop/start boundary before the manager can handle it.
private func replaceScan(_ manager: isolated CentralManager, id: UUID) throws -> (AsyncStream<Peripheral>, AsyncStream<String>) {
  let callbacks = AsyncStream<String>.makeStream()
  let recorder = CBMCentralManagerDelegateProxy()
  recorder.didDiscoverPeripheral = { _, _, _, _ in callbacks.continuation.yield("old discovery") }
  recorder.connectionEventDidOccur = { _, _, _ in callbacks.continuation.yield("new scan") }
  manager.delegate = recorder
  let backend = manager.centralManager
  let source = try #require(backend.retrievePeripherals(withIdentifiers: [id]).first)
  let delegate = try #require(backend.delegate)
  var old: AsyncStream<Peripheral>? = try manager.scanForPeripheralsStream(withServices: nil)
  delegate.centralManager(backend, didDiscover: source, advertisementData: [:], rssi: -44)
  withExtendedLifetime(old) {}
  old = nil
  manager.stopScan()
  let next = try manager.scanForPeripheralsStream(withServices: [UUID()])
  delegate.centralManager(backend, connectionEventDidOccur: .peerConnected, for: source)
  return (next, callbacks.stream)
}
