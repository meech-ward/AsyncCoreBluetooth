import AsyncObservable
import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Testing
import Foundation

@testable import AsyncCoreBluetooth

/// Retrieve known devices before connecting. Tests of the connecting state use
/// an out-of-range device so the transition cannot finish before the assertion.
struct ConnectionFixture {
  let manager = CentralManager(forceMock: true)
  let success: CBMPeripheralSpec
  let failureDelegate = MockPeripheral.Delegate(
    peripheralDidReceiveConnectionRequestResult: .failure(CBMError(.connectionFailed))
  )
  let device: Peripheral
  let unavailable: Peripheral
  let rejecting: Peripheral

  init() async throws {
    let success = MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate(), isKnown: true)
    let failure = MockPeripheral.makeDevice(delegate: failureDelegate, isKnown: true)
    let far = MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate(), isKnown: true, proximity: .outOfRange)
    self.success = success
    await simulatePeripherals([success, failure, far])
    try await requirePoweredOn(manager)
    let devices = await manager.retrievePeripherals(withIdentifiers: [success.identifier, failure.identifier, far.identifier])
    var byID = [UUID: Peripheral]()
    for item in devices { byID[await item.identifier] = item }
    device = try #require(byID[success.identifier])
    unavailable = try #require(byID[far.identifier])
    rejecting = try #require(byID[failure.identifier])
  }
}

extension BluetoothTests {
  @Suite struct ConnectToNewPeripheralTests {
    let fixture: ConnectionFixture
    var manager: CentralManager { fixture.manager }
    var device: Peripheral { fixture.device }
    var unavailable: Peripheral { fixture.unavailable }
    var rejecting: Peripheral { fixture.rejecting }

    init() async throws {
      fixture = try await ConnectionFixture()
    }

    @Test("Connection state starts at disconnected")
    func testConnectionStateStartsAtDisconnected() async throws {
      var states = await device.connectionState.stream.makeAsyncIterator()
      #expect(await states.next() == .disconnected(nil))
      #expect(await device.connectionState.current == .disconnected(nil))
    }

    @Test("A subscriber registered before connect receives the connecting transition")
    func testConnectionStateChangesToConnecting() async throws {
      var states = await unavailable.connectionState.stream.makeAsyncIterator()
      #expect(await states.next() == .disconnected(nil))
      await manager.connect(unavailable)
      #expect(await states.next() == .connecting)
      #expect(await unavailable.connectionState.current == .connecting)
    }

    @Test("A later subscriber starts at the pending connection")
    func testConnectionStateStartsAtDisconnectedAndChangesToConnecting() async throws {
      #expect(await unavailable.connectionState.current == .disconnected(nil))
      await manager.connect(unavailable)
      var states = await unavailable.connectionState.stream.makeAsyncIterator()
      #expect(await states.next() == .connecting)
    }

    @Test("Connect returns the connecting state immediately")
    func testConnectWithStreamUpdatesStreamStateToConnecting() async throws {
      var states = await manager.connect(unavailable).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      #expect(await unavailable.connectionState.current == .connecting)
    }

    @Test("Multiple listeners receive the same initial states")
    func testInitialConnectionStatesWorkForMultipleListeners() async throws {
      let observers = await Self.listeners(for: unavailable)
      await manager.connect(unavailable)
      for observer in observers {
        var states = observer.makeAsyncIterator()
        #expect(await states.next() == .disconnected(nil))
        #expect(await states.next() == .connecting)
      }
    }

    @Test("The current and observable values both reflect a successful connection")
    func testConnectionStateChangesToConnectingAndThenConnected() async throws {
      var states = await manager.connect(device).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .connected)
      #expect(await device.connectionState.current == .connected)
      #expect(await device.connectionState.observable == .connected)
    }

    @Test("A subscriber registered before connect sees the full connection sequence")
    func testConnectionStateChangesToConnectedInStream() async throws {
      var states = await device.connectionState.stream.makeAsyncIterator()
      await manager.connect(device)
      #expect(await states.next() == .disconnected(nil))
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .connected)
    }

    @Test("Connect returns a stream that reaches connected")
    func testConnectWithStreamIsConnected() async throws {
      var states = await manager.connect(device).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .connected)
    }

    @Test("Multiple subscribers receive the successful connection")
    func testInitialConnectedStateWorksForMultipleListeners() async throws {
      let observers = await Self.listeners(for: device)
      await manager.connect(device)
      for observer in observers {
        var states = observer.dropFirst(2).makeAsyncIterator()
        #expect(await states.next() == .connected)
      }
    }

    @Test("Connection state changes to failed")
    func testConnectionStateChangesToFailed() async throws {
      var states = await rejecting.connectionState.stream.makeAsyncIterator()
      await manager.connect(rejecting)
      #expect(await states.next() == .disconnected(nil))
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .failedToConnect(CBMError(.connectionFailed)))
      #expect(await rejecting.connectionState.current == .failedToConnect(CBMError(.connectionFailed)))
    }

    @Test("Connect returns a stream that reports failure")
    func testConnectWithStreamIsFailed() async throws {
      var states = await manager.connect(rejecting).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .failedToConnect(CBMError(.connectionFailed)))
    }

    @Test("Can successfully connect after failure")
    func testCanSuccessfullyConnectAfter() async throws {
      var states = await manager.connect(rejecting).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .failedToConnect(CBMError(.connectionFailed)))
      fixture.failureDelegate.peripheralDidReceiveConnectionRequestResult = .success(())
      await manager.connect(rejecting)
      #expect(await states.next() == .connecting)
      #expect(await states.next() == .connected)
    }

    @Test("Multiple subscribers receive connection failure")
    func testInitialFailedStateWorksForMultipleListeners() async throws {
      let observers = await Self.listeners(for: rejecting)
      await manager.connect(rejecting)
      for observer in observers {
        var states = observer.dropFirst(2).makeAsyncIterator()
        #expect(await states.next() == .failedToConnect(CBMError(.connectionFailed)))
      }
    }

    @Test("Repeated connect while connecting does not restart the attempt")
    func testConnectReturnsCurrentStateStreamWhenCalledWhileConnecting() async throws {
      var first = await manager.connect(unavailable).makeAsyncIterator()
      var second = await manager.connect(unavailable).makeAsyncIterator()
      #expect(await first.next() == .connecting)
      #expect(await second.next() == .connecting)
      await manager.cancelPeripheralConnection(unavailable)
      #expect(await first.next() == .disconnecting)
      #expect(await second.next() == .disconnecting)
      #expect(await first.next() == .disconnected(nil))
    }

    @Test("Repeated connect while connected only subscribes")
    func testConnectReturnsCurrentStateStreamWhenCalledWhileConnected() async throws {
      var first = await manager.connect(device).makeAsyncIterator()
      #expect(await first.next() == .connecting)
      #expect(await first.next() == .connected)
      var second = await manager.connect(device).makeAsyncIterator()
      #expect(await second.next() == .connected)
      await manager.cancelPeripheralConnection(device)
      #expect(await first.next() == .disconnecting)
      #expect(await second.next() == .disconnecting)
      #expect(await first.next() == .disconnected(nil))
    }

    @MainActor
    private static func listeners(for peripheral: Peripheral) async -> [StreamOf<PeripheralConnectionState>] {
      let state = peripheral.connectionState
      return (0..<3).map { _ in state.stream }
    }
  }
}
