import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth

@BluetoothActor
struct LinkAndPacketTests {
  @Test("Restoration exposes one radio phase and releases the session only after power is ready")
  func restoration() async throws {
    let session = Peripheral.Session(id: UUID())
    let link = LinkStorage(.connected, session: session, restoring: true)
    var history = link.transitions(capacity: 2).makeAsyncIterator()
    let state = BluetoothState(link.feed)
    #expect(state.current.isRestoring && state.current.session == nil)
    link.finishRestoration()
    #expect(state.current.session == session)
    link.update(.disconnected(nil))
    link.finishRestoration()
    #expect(state.current.session == nil)
    #expect(try await history.next(isolation: #isolation) == .connected)
    #expect(try await history.next(isolation: #isolation) == .disconnected(nil))
  }

  @Test("Leaving a shared attempt does not cancel another caller's result")
  func joined() async throws {
    let link = LinkStorage(.connecting, session: nil)
    let first = link.ticket()
    let joined = link.ticket()
    let leaving = Task { try await first.value }
    leaving.cancel()
    await #expect(throws: CancellationError.self) { try await leaving.value }
    #expect(link.current == .connecting)
    let session = Peripheral.Session(id: UUID())
    link.update(.connected, session: session)
    let result = try await joined.value
    #expect(result == session)
    let current = try await link.ticket().value
    #expect(current == session)
  }

  // Read at the first wakeup, even between synchronous sends. This test runs only
  // a two-value reader here. It never calls back into the Bluetooth actor.
  private final class InlineReader: TaskExecutor {
    func enqueue(_ job: consuming ExecutorJob) {
      job.runSynchronously(on: asUnownedTaskExecutor())
    }
  }

  @Test("A system retry keeps the screen listening and records the interruption")
  func systemRetry() async throws {
    let link = LinkStorage(.connected, session: Peripheral.Session(id: UUID()))
    let state = BluetoothState(link.feed)
    let history = link.transitions(capacity: 5)
    let screen = Task(executorPreference: InlineReader()) {
      await state.latestValues.prefix(2).reduce(into: [PeripheralConnectionPhase]()) { $0.append($1.phase) }
    }

    let reason = CBError(.connectionTimeout)
    link.update(.disconnected(reason), reconnecting: true)
    let retry = state.current
    #expect(retry.phase == .connecting && retry.session == nil)

    let waiting = link.ticket()
    let replacement = Peripheral.Session(id: UUID())
    link.update(.connected, session: replacement)
    link.update(.disconnected(nil))
    #expect(state.current.phase == .disconnected(nil))
    _ = consume link  // Close the streams so missing publications also fail promptly.

    let seen = await screen.value
    #expect(seen == [.connected, .connecting])
    #expect(try await waiting.value == replacement)
    var phases: [PeripheralConnectionPhase] = []
    for try await phase in history { phases.append(phase) }
    #expect(phases == [.connected, .disconnected(reason), .connecting, .connected, .disconnected(nil)])
  }

  @Test("A caller already waiting through a retry gets the final failure")
  func retryFailure() async {
    let link = LinkStorage(.connecting, session: nil)
    let waiting = link.ticket()
    link.update(.disconnected(CBError(.connectionTimeout)), reconnecting: true)

    let failure = CBError(.connectionFailed)
    link.update(.failedToConnect(failure))
    #expect(link.current == .failedToConnect(failure))
    _ = consume link
    await #expect(throws: failure) { try await waiting.value }
  }

  @Test("A late caller gets the original result across failure and reconnect")
  func delayed() async throws {
    let link = LinkStorage(.connecting, session: nil)
    let refused = link.ticket()
    link.update(.failedToConnect(CBError(.connectionFailed)))
    link.update(.connecting)
    let issued = link.ticket()
    let earlier = Peripheral.Session(id: UUID())
    link.update(.connected, session: earlier)
    var slow = BluetoothState(link.feed).latestValues.makeAsyncIterator()
    let first = await slow.next(isolation: #isolation)
    var phases = link.transitions(capacity: 4).makeAsyncIterator()
    link.update(.disconnected(nil))
    link.update(.connecting)
    let newAttempt = link.ticket()
    let later = Peripheral.Session(id: UUID())
    link.update(.connected, session: later)
    let last = await slow.next(isolation: #isolation)
    #expect(first?.phase == .connected && last?.phase == .connected)
    #expect(first?.session == earlier && last?.session == later)
    await #expect(throws: CBError(.connectionFailed)) { try await refused.value }
    #expect(try await issued.value == earlier)
    #expect(try await newAttempt.value == later)
    let expected: [PeripheralConnectionPhase] = [.connected, .disconnected(nil), .connecting, .connected]
    for phase in expected {
      let actual = try await phases.next(isolation: #isolation)
      #expect(actual == phase)
    }
  }

  @Test("Retiring the owner revokes the session even if the last radio phase was connected")
  func retired() async {
    let state: BluetoothState<Peripheral.Link>
    do {
      let link = LinkStorage(.connected, session: Peripheral.Session(id: UUID()))
      state = BluetoothState(link.feed)
      #expect(state.current.session != nil)
    }
    var reader = state.latestValues.makeAsyncIterator()
    let final = await reader.next(isolation: #isolation)
    #expect(final?.phase == .connected && final?.session == nil)
    #expect(await reader.next(isolation: #isolation) == nil)
  }

  @Test("A vanished owner finishes a pending attempt with a domain error")
  func abandoned() async {
    let pending: LinkStorage.Ticket
    do {
      let link = LinkStorage(.connecting, session: nil)
      pending = link.ticket()
    }
    await #expect(throws: CentralManager.RequestError.sessionUnavailable) { try await pending.value }
  }

  // Only the packet fixtures need to construct local Core Bluetooth attributes.
  #if os(iOS) || os(macOS)
    private func makeMeasurement(on service: Service? = nil, notifying: Bool = true) -> Characteristic.Publication {
      let raw = CBMutableCharacteristic(
        type: CBUUID(string: "2A37"),
        properties: [.read, .notify],
        value: nil,
        permissions: .readable
      )
      return Characteristic.Publication(characteristic: raw, service: service, isNotifying: notifying)
    }

    @Test("Recovery claims only a unique replacement after an attached handle expires")
    func notificationRecovery() {
      let service = Service.Publication(
        service: CBMutableService(type: CBUUID(string: "180D"), primary: true),
        peripheral: nil
      )
      let first = makeMeasurement()
      let replacement = makeMeasurement(on: service.handle, notifying: false)
      let path = NotificationPath(service: service.handle.uuid, field: first.handle.uuid)
      let readers = NotificationGroup(path)
      let services = [service.handle]
      service.setCharacteristics([replacement.handle])

      #expect(!readers.isRecovering(service.handle, in: services))
      readers.attach(first.handle)
      first.invalidate(PeripheralOperationError.invalidated, packetError: PeripheralOperationError.invalidated)
      #expect(readers.isRecovering(service.handle, in: services))

      // The caller can still select an instance when automatic discovery cannot.
      let duplicate = makeMeasurement(on: service.handle, notifying: false)
      service.setCharacteristics([replacement.handle, duplicate.handle])
      #expect(!readers.isRecovering(service.handle, in: services))
      service.setCharacteristics([replacement.handle])
      readers.end(nil)
      #expect(!readers.isRecovering(service.handle, in: services))
    }

    @Test("Two same-UUID handles deliver independent packets, failures and final snapshots")
    func independentSubscriptions() async throws {
      let first = makeMeasurement()
      let second = makeMeasurement()
      #expect(first.handle.uuid == second.handle.uuid)
      #expect(first.handle !== second.handle)
      first.update(result: .success(Data([1])))
      var log = first.handle.packets(capacity: 2).makeAsyncIterator()
      var slow = first.handle.packets(capacity: 1).makeAsyncIterator()
      var other = second.handle.packets().makeAsyncIterator()
      first.update(result: .success(Data([72])))
      second.update(result: .success(Data([74])))
      first.update(result: .failure(CBError(.notConnected)))
      #expect(first.handle.error.current as? CBError == CBError(.notConnected))
      #expect(first.handle.value.current == Data([72]))
      first.update(result: .success(Data([72])))
      #expect(first.handle.error.current == nil)
      first.invalidate(PeripheralOperationError.invalidated, packetError: PeripheralOperationError.invalidated)
      #expect(!first.handle.isValid && !first.handle.isNotifying.current)
      #expect(second.handle.isValid && second.handle.isNotifying.current)
      second.invalidate(PeripheralOperationError.invalidated, packetError: PeripheralOperationError.invalidated)
      #expect(try await log.next(isolation: #isolation) == Data([72]))
      #expect(try await log.next(isolation: #isolation) == Data([72]))
      await #expect(throws: PeripheralOperationError.invalidated) {
        try await log.next(isolation: #isolation)
      }
      #expect(try await slow.next(isolation: #isolation) == Data([72]))
      await #expect(throws: Characteristic.PacketError.overflow) {
        try await slow.next(isolation: #isolation)
      }
      #expect(try await slow.next(isolation: #isolation) == nil)
      #expect(try await other.next(isolation: #isolation) == Data([74]))
      await #expect(throws: PeripheralOperationError.invalidated) {
        try await other.next(isolation: #isolation)
      }
      var late = first.handle.packets().makeAsyncIterator()
      await #expect(throws: PeripheralOperationError.invalidated) {
        try await late.next(isolation: #isolation)
      }
    }

    @Test("A lost link drains its last packet and reports the cause. A local stop ends cleanly.")
    func linkEnd() async throws {
      let reason = CBError(.connectionTimeout)
      let lost = makeMeasurement()
      var replies = lost.handle.packets().makeAsyncIterator()
      lost.update(result: .success(Data([42])))
      let error = Peripheral.packetError(reason: reason, requested: false, reconnecting: true)
      lost.invalidate(PeripheralConnectionError.disconnectedWhileWorking, packetError: error)
      #expect(try await replies.next(isolation: #isolation) == Data([42]))
      await #expect(throws: reason) {
        try await replies.next(isolation: #isolation)
      }
      #expect(try await replies.next(isolation: #isolation) == nil)
      let unexplained = Peripheral.packetError(reason: nil, requested: false, reconnecting: false)
      #expect(unexplained as? PeripheralConnectionError == .disconnectedWhileWorking)
      let stopped = makeMeasurement()
      var idle = stopped.handle.packets().makeAsyncIterator()
      let clean = Peripheral.packetError(reason: nil, requested: true, reconnecting: false)
      stopped.invalidate(PeripheralConnectionError.disconnectedWhileWorking, packetError: clean)
      #expect(try await idle.next(isolation: #isolation) == nil)
    }

    @Test("Loss upstream reaches every recorder even if its individual buffer has space")
    func upstreamLoss() async throws {
      let value = makeMeasurement()
      let recorders = [value.handle.packets(capacity: 4), value.handle.packets(capacity: 16)]
      value.update(result: .success(Data([0])))
      value.invalidate(
        PeripheralOperationError.callbackOverflow,
        packetError: PeripheralOperationError.callbackOverflow
      )
      for recorder in recorders {
        var log = recorder.makeAsyncIterator()
        #expect(try await log.next(isolation: #isolation) == Data([0]))
        await #expect(throws: PeripheralOperationError.callbackOverflow) {
          try await log.next(isolation: #isolation)
        }
        #expect(try await log.next(isolation: #isolation) == nil)
      }
    }
  #endif
}
