import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth
@testable import CoreBluetoothMock

// No radio or timers. Hold the executor for the script so delegate delivery
// cannot race ahead of the next command. A connection event marks each barrier.
private final class ScanBackend: CBMCentralManager, @unchecked Sendable {
  let source = CBMPeripheralPreview(CBMPeripheralSpec.simulatePeripheral().build(), state: .disconnected)
  let stopped = AsyncStream<Void>.makeStream()
  var power = CBMManagerState.poweredOn
  override var state: CBMManagerState { power }
  private(set) var connections = 0

  override func scanForPeripherals(withServices services: [CBMUUID]?, options: [String: Any]? = nil) {
    isScanning = true
  }

  override func stopScan() {
    isScanning = false
    stopped.continuation.yield()
  }

  override func retrievePeripherals(withIdentifiers identifiers: [UUID]) -> [CBMPeripheral] {
    identifiers.contains(source.identifier) ? [source] : []
  }

  override func connect(_ peripheral: CBMPeripheral, options: [String: Any]? = nil) {
    connections += 1
  }
}

private func install(_ manager: isolated CentralManager) {
  let backend = ScanBackend(true)
  backend.delegate = manager.centralManager.delegate
  manager.centralManager = backend
}

private func dropAndRestart(_ manager: isolated CentralManager) throws {
  for _ in 0..<32 {
    _ = try manager.scanForPeripheralsStream(withServices: nil)
  }
  try manager.scanForPeripherals(withServices: nil)
}

private func fillQueue(_ manager: isolated CentralManager, replacing: Bool) throws {
  let backend = try #require(manager.centralManager as? ScanBackend)
  let delegate = try #require(backend.delegate)
  try manager.scanForPeripherals(withServices: nil)
  // The consumer can take the first control event, but cannot finish it yet.
  delegate.centralManager(backend, connectionEventDidOccur: .peerConnected, for: backend.source)
  for _ in 0..<300 {
    delegate.centralManager(backend, didDiscover: backend.source, advertisementData: [:], rssi: -90)
  }
  if replacing {
    manager.stopScan()
    try manager.scanForPeripherals(withServices: nil)
    delegate.centralManager(backend, didDiscover: backend.source, advertisementData: [:], rssi: -31)
  }
  delegate.centralManager(backend, connectionEventDidOccur: .peerDisconnected, for: backend.source)
}

private func queueDiscoveries(_ manager: isolated CentralManager) throws {
  let backend = try #require(manager.centralManager as? ScanBackend)
  let delegate = try #require(backend.delegate)
  for _ in 0..<256 {
    delegate.centralManager(backend, didDiscover: backend.source, advertisementData: [:], rssi: -65)
  }
}

private func powerCycle(_ manager: isolated CentralManager) async throws {
  let backend = try #require(manager.centralManager as? ScanBackend)
  let delegate = try #require(backend.delegate)
  let peripheral = try #require(await manager.retrievePeripheral(withIdentifier: backend.source.identifier))
  backend.power = .poweredOff
  delegate.centralManagerDidUpdateState(backend)
  backend.power = .poweredOn
  delegate.centralManagerDidUpdateState(backend)

  #expect(throws: CentralManagerError.notPoweredOn) {
    try manager.scanForPeripherals(withServices: nil)
  }
  #expect(!backend.isScanning)
  await manager.connect(peripheral)
  #expect(backend.connections == 0)
  #expect(await manager.retrievePeripheral(withIdentifier: backend.source.identifier) == nil)
}

private func makeManager(delegate: sending CBMCentralManagerDelegate? = nil) async throws -> CentralManager {
  let manager = CentralManager(delegate: delegate, forceMock: true)
  await simulatePeripherals([CBMPeripheralSpec.simulatePeripheral().build()])
  try await requirePoweredOn(manager)
  await install(manager)
  return manager
}

extension BluetoothTests {
  @Suite struct ScanRaceTests {
    @Test("Releasing the last scan consumer allows an immediate replacement")
    func immediateRestart() async throws {
      let manager = try await makeManager()
      try await dropAndRestart(manager)
      #expect(await manager.centralManager.isScanning)
      #expect(await manager.isScanning.current)
      await manager.stopScan()
    }

    @Test("The scan queue bounds active discoveries and frees capacity on restart", arguments: [true, false])
    func pendingCapacity(replacing: Bool) async throws {
      let results = AsyncStream<Int>.makeStream()
      let recorder = CBMCentralManagerDelegateProxy()
      recorder.didDiscoverPeripheral = { _, _, _, rssi in results.continuation.yield(rssi.intValue) }
      recorder.connectionEventDidOccur = { _, event, _ in
        if event == .peerConnected {
          results.continuation.yield(0)
        }
        else {
          results.continuation.finish()
        }
      }
      let manager = try await makeManager(delegate: recorder)
      try await fillQueue(manager, replacing: replacing)
      var received: [Int] = []
      for await value in results.stream { received.append(value) }
      #expect(received.first == 0)
      let expected = replacing ? [-31] : Array(repeating: -90, count: 256)
      #expect(Array(received.dropFirst()) == expected)
      #expect(await manager.peripheralsScanned.current.count == 1)
      await manager.stopScan()
    }

    @Test("Queued power loss prevents commands until the new state has reached the manager")
    func pendingPowerLoss() async throws {
      let manager = try await makeManager()
      var states = await manager.bleState.stream.makeAsyncIterator()
      #expect(await states.next() == .poweredOn)
      try await powerCycle(manager)
      #expect(await states.next() == .poweredOff)
      #expect(await states.next() == .poweredOn)
      #expect(!(await manager.isScanning.current))
      #expect(await manager.centralManager.isScanning == false)
      try await manager.scanForPeripherals(withServices: nil)
      #expect(await manager.isScanning.current)
      await manager.stopScan()
    }

    @Test("Tearing down a manager under load finishes a retained scan and stops its backend")
    func releaseManager() async throws {
      var owner: CentralManager? = try await makeManager()
      let released = { [weak owner] in owner == nil }
      let backend = try #require(await owner?.centralManager as? ScanBackend)
      var stopped = backend.stopped.stream.makeAsyncIterator()
      let devices = try #require(try await owner?.scanForPeripheralsStream(withServices: nil))
      let state = await owner?.isScanning
      let scanning = try #require(state)
      #expect(scanning.current)
      try await queueDiscoveries(try #require(owner))
      owner = nil
      #expect(await stopped.next() != nil)
      #expect(released())
      #expect(!scanning.current)
      // Already delivered devices may remain buffered. The scan stream must end.
      var seen = 0
      for await _ in devices { seen += 1 }
      #expect(seen <= 1)
    }
  }
}
