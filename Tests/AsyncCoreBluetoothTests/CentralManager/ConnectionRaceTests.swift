import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth
@testable import CoreBluetoothMock

// The test drives every result explicitly, including results queued before
// the manager can consume them. No advertising timers or sleep intervals.
private final class ScriptedCentral: CBMCentralManager, @unchecked Sendable {
  let source = CBMPeripheralPreview(CBMPeripheralSpec.simulatePeripheral().build(), state: .disconnected)
  private(set) var cancellations = 0
  override var state: CBMManagerState { .poweredOn }

  override func retrievePeripherals(withIdentifiers identifiers: [UUID]) -> [CBMPeripheral] {
    identifiers.contains(source.identifier) ? [source] : []
  }

  override func connect(_ peripheral: CBMPeripheral, options: [String: Any]? = nil) {}
  override func cancelPeripheralConnection(_ peripheral: CBMPeripheral) {
    cancellations += 1
    source.state = .disconnecting
  }
}

private enum Step: Sendable {
  case connect, cancel, success, failure, disconnected, reconnecting
}

// Keep one actor turn for the whole script. The system connection event
// marks the end of the batch on the same ordered delegate channel.
private func enqueue(_ steps: [Step], on manager: isolated CentralManager, device: Peripheral) async throws {
  let backend = try #require(manager.centralManager as? ScriptedCentral)
  let delegate = try #require(backend.delegate)
  let source = backend.source
  for step in steps {
    switch step {
    case .connect: await manager.connect(device)
    case .cancel: await manager.cancelPeripheralConnection(device)
    case .success: delegate.centralManager(backend, didConnect: source)
    case .failure: delegate.centralManager(backend, didFailToConnect: source, error: CBMError(.connectionFailed))
    case .disconnected: delegate.centralManager(backend, didDisconnectPeripheral: source, error: nil)
    case .reconnecting:
      source.state = .connecting
      delegate.centralManager(backend, didDisconnectPeripheral: source, timestamp: 42, isReconnecting: true, error: CBMError(.peripheralDisconnected))
    }
  }
  delegate.centralManager(backend, connectionEventDidOccur: .peerDisconnected, for: source)
}

private func installBackend(on manager: isolated CentralManager) -> UUID {
  let backend = ScriptedCentral(true)
  backend.delegate = manager.centralManager.delegate
  manager.centralManager = backend
  return backend.source.identifier
}

extension BluetoothTests {
  @Suite struct ConnectionRaceTests {
    let manager: CentralManager
    let reportedReconnect = AsyncStream<Bool>.makeStream()
    let batchFinished = AsyncStream<Void>.makeStream()
    let device: Peripheral

    init() async throws {
      let recorder = CBMCentralManagerDelegateProxy()
      recorder.didDisconnect = { [flag = reportedReconnect.continuation] _, _, _, reconnecting, _ in flag.yield(reconnecting) }
      recorder.connectionEventDidOccur = { [done = batchFinished.continuation] _, _, _ in done.yield() }
      manager = CentralManager(delegate: recorder, forceMock: true)
      await simulatePeripherals([CBMPeripheralSpec.simulatePeripheral().build()])
      try await requirePoweredOn(manager)
      let id = await installBackend(on: manager)
      let central = manager
      device = try #require(await central.retrievePeripheral(withIdentifier: id))
    }

    private func expect(_ steps: [Step], states expected: [PeripheralConnectionState]) async throws {
      let state = await device.connectionState
      var states = state.stream.makeAsyncIterator()
      #expect(await states.next() == state.current)
      try await enqueue(steps, on: manager, device: device)
      var marker = batchFinished.stream.makeAsyncIterator()
      try #require(await marker.next() != nil)
      for state in expected {
        #expect(await states.next() == state)
      }
      #expect(state.current == expected.last)
    }

    @Test("A queued success just before cancellation cannot activate the session")
    func successBeforeCancellation() async throws {
      try await expect([.connect, .success, .cancel, .disconnected], states: [.connecting, .disconnecting, .disconnected(nil)])
    }

    @Test("A failure while disconnecting has one terminal result even if disconnect arrives later")
    func failureDuringCancellation() async throws {
      try await expect([.connect, .cancel, .failure, .disconnected], states: [.connecting, .disconnecting, .failedToConnect(CBMError(.connectionFailed))])
    }

    @Test("A reported system reconnect cannot reverse an explicit cancellation")
    func cancellationWins() async throws {
      try await expect([.connect, .cancel, .reconnecting, .success], states: [.connecting, .disconnecting, .disconnected(CBMError(.peripheralDisconnected))])
      // The wrapper cancels the new system attempt, while legacy clients
      // still see the SDK callback exactly as delivered.
      let backend = try #require(await manager.centralManager as? ScriptedCentral)
      #expect(backend.cancellations == 2)
      reportedReconnect.continuation.finish()
      var flags = reportedReconnect.stream.makeAsyncIterator()
      #expect(await flags.next() == true)
    }

    @Test("A delayed disconnect cannot resurrect an ended session")
    func lateReconnect() async throws {
      try await expect([.connect, .success, .disconnected, .reconnecting, .success], states: [.connecting, .connected, .disconnected(nil)])
    }

    @Test("Callbacks captured before a retry cannot decide its outcome", arguments: [Step.success, .failure, .disconnected, .reconnecting])
    fileprivate func queuedBeforeRetry(_ stale: Step) async throws {
      try await expect([.connect, .cancel, .disconnected], states: [.connecting, .disconnecting, .disconnected(nil)])
      try await expect([stale, .connect], states: [.connecting])
      try await expect([.success], states: [.connected])
    }

    @Test("System reconnects preserve valid outcomes already queued in the same batch")
    func automaticReconnect() async throws {
      try await expect([.connect, .success, .reconnecting, .success], states: [.connecting, .connected, .disconnected(CBMError(.peripheralDisconnected)), .connecting, .connected])
    }
  }
}
