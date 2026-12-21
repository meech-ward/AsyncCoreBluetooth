import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Foundation
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  @Suite struct CentralDelegateTests {
    let spec = MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate(), isKnown: true, proximity: .outOfRange)

    init() async {
      await simulatePeripherals([spec])
    }

    @Test("The delegate can recover a restored connection and stop its scan after power on")
    @MainActor
    func restoration() async throws {
      let id = UUID()
      let service = CBUUID(string: "180D")
      let legacy = AsyncStream<String>.makeStream()
      let recorder = CBMCentralManagerDelegateProxy()
      recorder.willRestoreState = { _, dictionary in
        let ids = (dictionary[CBMCentralManagerRestoredStatePeripheralsKey] as? [CBMPeripheral])?.map(\.identifier)
        let services = dictionary[CBMCentralManagerRestoredStateScanServicesKey] as? [CBMUUID]
        let options = dictionary[CBMCentralManagerRestoredStateScanOptionsKey] as? [String: Any]
        let duplicates = options?[CBMCentralManagerScanOptionAllowDuplicatesKey] as? Bool
        let solicited = options?[CBMCentralManagerScanOptionSolicitedServiceUUIDsKey] as? [CBMUUID]
        let matches = ids == [id] && services == [service] && duplicates == true && solicited == [service]
        legacy.continuation.yield(matches ? "restore" : "unexpected restoration data")
      }
      recorder.didUpdateState = { _ in legacy.continuation.yield("state") }
      CBMCentralManagerMock.simulateStateRestoration = { key in
        guard key == "restore-test" else { return nil }
        let spec = CBMPeripheralSpec.simulatePeripheral(identifier: id, proximity: .near)
          .connected(name: "Restored", services: [], delegate: MockPeripheral.Delegate())
          .build()
        return [
          CBMCentralManagerRestoredStatePeripheralsKey: [spec],
          CBMCentralManagerRestoredStateScanServicesKey: [service],
          CBMCentralManagerRestoredStateScanOptionsKey: [
            CBMCentralManagerScanOptionAllowDuplicatesKey: true,
            CBMCentralManagerScanOptionSolicitedServiceUUIDsKey: [service],
          ],
        ]
      }
      defer { CBMCentralManagerMock.simulateStateRestoration = nil }
      let manager = CentralManager(
        delegate: recorder,
        options: [CBMCentralManagerOptionRestoreIdentifierKey: "restore-test"],
        forceMock: true
      )
      try await requirePoweredOn(manager)
      var callbacks = legacy.stream.makeAsyncIterator()
      #expect(await callbacks.next() == "restore")
      #expect(await callbacks.next() == "state")
      let restored = try #require(await manager.retrievePeripheral(withIdentifier: id))
      #expect(restored.connectionState.current == .connected)
      // Nordic 1.1.2 resumes scanning when restoration includes scan options.
      #expect(manager.isScanning.current)
      await manager.stopScan()
      #expect(manager.isScanning.current == false)
      #expect(await manager.retrievePeripheral(withIdentifier: id) === restored)
      var cancelled = await manager.cancelPeripheralConnection(restored).makeAsyncIterator()
      #expect(await cancelled.next() == .disconnecting)
      #expect(await cancelled.next() == .disconnected(nil))
    }

    @Test("System connection events, ANCS, and timestamped reconnects preserve delegate order")
    func connectionEvents() async throws {
      let legacy = AsyncStream<String>.makeStream()
      let recorder = CBMCentralManagerDelegateProxy()
      recorder.connectionEventDidOccur = { _, _, _ in legacy.continuation.yield("system") }
      recorder.didUpdateANCSAuthorization = { _, _ in legacy.continuation.yield("authorization") }
      recorder.didDisconnect = { _, _, timestamp, reconnecting, error in
        if reconnecting, timestamp == 123.5, (error as? CBMError)?.code == .peripheralDisconnected {
          legacy.continuation.yield("reconnecting")
        }
        else if !reconnecting, timestamp == 127.5, error == nil {
          legacy.continuation.yield("ended")
        }
        else {
          legacy.continuation.yield("unexpected disconnect details")
        }
      }
      recorder.didConnect = { _, _ in legacy.continuation.yield("connected") }
      let manager = CentralManager(delegate: recorder, queue: DispatchQueue(label: "CentralDelegate"), forceMock: true)
      try await requirePoweredOn(manager)
      let device = try #require(await manager.retrievePeripheral(withIdentifier: spec.identifier))
      var states = await manager.connect(device).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      try await deliverConnectionEvents(manager, id: spec.identifier)
      var callbacks = legacy.stream.makeAsyncIterator()
      for name in ["system", "authorization", "reconnecting", "connected", "ended"] {
        #expect(await callbacks.next() == name)
      }
      #expect(await states.next() == .disconnected(CBMError(.peripheralDisconnected)))
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .connected)
      #expect(await states.next() == .disconnected(nil))
    }

    @Test("A late connection result cannot revive a cancelled attempt")
    func cancelledAttempt() async throws {
      let callbacks = AsyncStream<String>.makeStream()
      let recorder = CBMCentralManagerDelegateProxy()
      recorder.didConnect = { _, _ in callbacks.continuation.yield("connected") }
      recorder.didFailToConnect = { _, _, _ in callbacks.continuation.yield("failed") }
      recorder.connectionEventDidOccur = { _, _, _ in callbacks.continuation.finish() }
      let manager = CentralManager(delegate: recorder, forceMock: true)
      try await requirePoweredOn(manager)
      let device = try #require(await manager.retrievePeripheral(withIdentifier: spec.identifier))
      await manager.connect(device)
      var states = await manager.cancelPeripheralConnection(device).makeAsyncIterator()
      #expect(await states.next() == .disconnecting)
      try #require(await states.next() == .disconnected(nil))
      try await deliverLateResults(manager, id: spec.identifier)
      var results: [String] = []
      for await result in callbacks.stream { results.append(result) }
      #expect(results == ["connected", "failed"])
      #expect(await device.connectionState.current == .disconnected(nil))
    }

    @Test("Repeated discoveries forward the original advertisement and RSSI while the scan yields one device")
    func duplicateAdvertisements() async throws {
      let legacy = AsyncStream<Int>.makeStream()
      let recorder = CBMCentralManagerDelegateProxy()
      recorder.didDiscoverPeripheral = { _, _, data, rssi in
        let name = data[CBMAdvertisementDataLocalNameKey] as? String
        let index = data["opaque"] as? Int
        legacy.continuation.yield(name == "device" && index == -rssi.intValue ? -rssi.intValue : 0)
      }
      let manager = CentralManager(delegate: recorder, forceMock: true)
      try await requirePoweredOn(manager)
      var devices = try await manager.scanForPeripheralsStream(withServices: nil).makeAsyncIterator()
      try await deliverAdvertisements(manager, id: spec.identifier)
      var calls = legacy.stream.makeAsyncIterator()
      for index in 1...2 { #expect(await calls.next() == index) }
      await manager.stopScan()
      let device = try #require(await devices.next())
      #expect(await devices.next() == nil)
      #expect(await device.identifier == spec.identifier)
    }

    @Test("Releasing the manager closes the stream and stops an in-flight scan")
    func releaseDuringScan() async throws {
      var manager: CentralManager? = CentralManager(forceMock: true)
      let released = { [weak manager] in manager == nil }
      try await requirePoweredOn(try #require(manager))
      let backend = try #require(await manager?.centralManager)
      var devices = try #require(try await manager?.scanForPeripheralsStream(withServices: nil)).makeAsyncIterator()
      let stopped = AsyncStream<Bool>.makeStream()
      let token = backend.observe(\.isScanning, options: [.new]) { _, change in
        if let value = change.newValue { stopped.continuation.yield(value) }
      }
      defer { token.invalidate() }
      manager = nil
      #expect(await devices.next() == nil)
      #expect(await stopped.stream.first { !$0 } == false)
      #expect(released())
    }

    @Test("Releasing the manager cancels pending connections and signals retained peripherals")
    func releaseDuringConnection() async throws {
      var manager: CentralManager? = CentralManager(forceMock: true)
      let released = { [weak manager] in manager == nil }
      try await requirePoweredOn(try #require(manager))
      let peripheral = try #require(await manager?.retrievePeripheral(withIdentifier: spec.identifier))
      var states = try #require(await manager?.connect(peripheral)).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      manager = nil
      #expect(await states.next() == .disconnected(CBMError(.operationCancelled)))
      #expect(await peripheral.withCBPeripheral { $0.state == .disconnected })
      #expect(released())
    }
  }
}

private func deliverConnectionEvents(_ manager: isolated CentralManager, id: UUID) throws {
  let backend = manager.centralManager
  let delegate = try #require(backend.delegate)
  let source = try #require(backend.retrievePeripherals(withIdentifiers: [id]).first)
  delegate.centralManager(backend, connectionEventDidOccur: .peerConnected, for: source)
  delegate.centralManager(backend, didUpdateANCSAuthorizationFor: source)
  delegate.centralManager(backend, didDisconnectPeripheral: source, timestamp: 123.5, isReconnecting: true, error: CBMError(.peripheralDisconnected))
  delegate.centralManager(backend, didConnect: source)
  delegate.centralManager(backend, didDisconnectPeripheral: source, timestamp: 127.5, isReconnecting: false, error: nil)
}

private func deliverAdvertisements(_ manager: isolated CentralManager, id: UUID) throws {
  let backend = manager.centralManager
  let delegate = try #require(backend.delegate)
  let source = try #require(backend.retrievePeripherals(withIdentifiers: [id]).first)
  for index in 1...2 {
    delegate.centralManager(
      backend,
      didDiscover: source,
      advertisementData: [
        "opaque": index, CBMAdvertisementDataLocalNameKey: "device",
      ],
      rssi: NSNumber(value: -index)
    )
  }
}

private func deliverLateResults(_ manager: isolated CentralManager, id: UUID) throws {
  let backend = manager.centralManager
  let delegate = try #require(backend.delegate)
  let source = try #require(backend.retrievePeripherals(withIdentifiers: [id]).first)
  delegate.centralManager(backend, didConnect: source)
  delegate.centralManager(backend, didFailToConnect: source, error: CBMError(.connectionFailed))
  delegate.centralManager(backend, connectionEventDidOccur: .peerDisconnected, for: source)
}
