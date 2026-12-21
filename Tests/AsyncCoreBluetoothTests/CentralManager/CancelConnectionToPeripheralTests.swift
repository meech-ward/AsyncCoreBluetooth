import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  @Suite struct CancelConnectionToPeripheralTests {
    let fixture: ConnectionFixture
    var manager: CentralManager { fixture.manager }
    var device: Peripheral { fixture.device }

    init() async throws {
      fixture = try await ConnectionFixture()
    }

    @Test("Device disconnecting changes connection state with error")
    func testDeviceDisconnectingChangesConnectionStateWithError() async throws {
      var states = await manager.connect(device).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      try #require(await states.next() == .connected)
      let error = CBError(.peripheralDisconnected)
      await MainActor.run { [spec = fixture.success] in spec.simulateDisconnection(withError: error) }
      #expect(await states.next() == .disconnected(error))
      #expect(await device.connectionState.current == .disconnected(error))
    }

    @Test("Cancel changes state to disconnecting and disconnected without error")
    func testCancelConnectionChangesStateToDisconnectingAndDisconnectedWithoutError() async throws {
      var states = await manager.connect(device).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      try #require(await states.next() == .connected)
      await manager.cancelPeripheralConnection(device)
      #expect(await states.next() == .disconnecting)
      #expect(await states.next() == .disconnected(nil))
      #expect(await device.connectionState.current == .disconnected(nil))
    }

    @Test("Cancel returns a stream of the actual disconnection sequence")
    func testCancelConnectionReturnsAsyncStream() async throws {
      try #require(await manager.connect(device).first { $0 == .connected } == .connected)
      var states = await manager.cancelPeripheralConnection(device).makeAsyncIterator()
      #expect(await states.next() == .disconnecting)
      #expect(await states.next() == .disconnected(nil))
    }

    @Test("Cancel before connecting or during cancellation is idempotent")
    func testCancelConnectReturnsStateStreamWhenCalledWhileDisconnected() async throws {
      var states = await manager.cancelPeripheralConnection(device).makeAsyncIterator()
      #expect(await states.next() == .disconnected(nil))
      await manager.connect(device)
      #expect(await states.next() == .connecting)
      try #require(await states.next() == .connected)
      await manager.cancelPeripheralConnection(device)
      var duplicate = await manager.cancelPeripheralConnection(device).makeAsyncIterator()
      #expect(await duplicate.next() == .disconnecting)
      #expect(await states.next() == .disconnecting)
      #expect(await states.next() == .disconnected(nil))
      var final = await manager.cancelPeripheralConnection(device).makeAsyncIterator()
      #expect(await final.next() == .disconnected(nil))
    }

    @Test("Cancel after a connection failure keeps the failure visible")
    func testCancelConnectReturnsStateStreamWhenCalledAfterFailure() async throws {
      let error = CBMError(.connectionFailed)
      var states = await manager.connect(fixture.rejecting).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      try #require(await states.next() == .failedToConnect(error))
      var cancelled = await manager.cancelPeripheralConnection(fixture.rejecting).makeAsyncIterator()
      #expect(await cancelled.next() == .failedToConnect(error))
    }

    @Test("Turning off Bluetooth resolves pending connections")
    func pendingConnectionDuringPowerLoss() async throws {
      var states = await manager.connect(fixture.unavailable).makeAsyncIterator()
      #expect(await states.next() == .connecting)
      await MainActor.run { CBMCentralManagerMock.simulatePowerOff() }
      #expect(await states.next() == .disconnected(CBMError(.notConnected)))
    }
  }
}
