@preconcurrency import CoreBluetoothMock
import Foundation
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  @MainActor
  @Suite struct CentralManagerStateTests {
    init() {
      CBMCentralManagerMock.simulateInitialState(.poweredOff)
      CBMCentralManagerMock.simulatePeripherals([MockPeripheral.makeDevice(delegate: MockPeripheral.Delegate())])
    }

    @Test("Native work defaults to a private serial queue and respects explicit main delivery")
    func executorChoice() async {
      // The actor executor exists before start. Do not initialize a native backend.
      #if !targetEnvironment(simulator)
        #expect(await runsOnMainThread(CentralManager()) == false)
      #endif
      #expect(await runsOnMainThread(CentralManager(queue: .main, forceMock: true)))
      #expect(await runsOnMainThread(CentralManager(forceMock: true)))
      #expect(await runsOnMainThread(CentralManager(queue: DispatchQueue(label: "Test.private"), forceMock: true)) == false)
    }

    @Test("Initial state defaults to unknown")
    func testInitialStateUnknown() async throws {
      CBMCentralManagerMock.simulateInitialState(.unknown)
      let manager = CentralManager(forceMock: true)
      #expect(manager.bleState.current == .unknown)
      var states = await manager.start().makeAsyncIterator()
      #expect(await states.next() == .unknown)
    }

    @Test("The state property updates before the powered-on event")
    func testInitialStatePropertyAfterStart() async throws {
      CBMCentralManagerMock.simulateInitialState(.poweredOn)
      let manager = CentralManager(forceMock: true)
      try await requirePoweredOn(manager)
      #expect(manager.bleState.current == .poweredOn)
    }

    @Test("Repeated starts replay the latest state and deliver future transitions independently")
    func testInitialStateSequenceAfterStart() async throws {
      CBMCentralManagerMock.simulateInitialState(.poweredOn)
      let manager = CentralManager(forceMock: true)
      var first = await manager.start().makeAsyncIterator()
      #expect(await first.next() == .unknown)
      #expect(await first.next() == .poweredOn)
      var second = await manager.start().makeAsyncIterator()
      #expect(await second.next() == .poweredOn)
      CBMCentralManagerMock.simulatePowerOff()
      #expect(await first.next() == .poweredOff)
      #expect(await second.next() == .poweredOff)
    }
  }
}

func requirePoweredOn(_ manager: CentralManager) async throws {
  let state = await manager.start().first { $0 == .poweredOn }
  try #require(state == .poweredOn)
}

private func runsOnMainThread(_ manager: isolated CentralManager) -> Bool {
  Thread.isMainThread
}
