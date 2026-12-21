import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth

@BluetoothActor
struct RestorationTests {
  @Test("A rejected scan or lookup leaves Bluetooth stopped and restoration open")
  func beforeStart() async throws {
    let central = CentralManager(options: [CBCentralManagerOptionRestoreIdentifierKey: "test.monitor"])
    let id = UUID()
    let heart = BluetoothUUID(assignedNumber: 0x180D)

    await #expect(throws: CentralManagerError.notPoweredOn) {
      try await central.retrievePeripheral(withIdentifier: id)
    }
    await #expect(throws: CentralManagerError.notPoweredOn) {
      try await central.retrievePeripherals(withIdentifiers: [id])
    }
    await #expect(throws: CentralManagerError.notPoweredOn) {
      try await central.retrieveConnectedPeripherals(withServices: [heart])
    }
    #expect(throws: CentralManagerError.notPoweredOn) {
      try central.scanForPeripherals(withServices: [heart])
    }

    #expect(!central.hasStarted)
    _ = try central.restoredNotifications(for: .init(assignedNumber: 0x2A37), in: heart, on: id)
  }

  @Test("A cancelled recorder cannot drain a buffered packet on its first next()")
  func cancelledBeforeIteration() async throws {
    let central = CentralManager(options: [CBCentralManagerOptionRestoreIdentifierKey: "test.monitor"])
    let packets = try central.restoredNotifications(
      for: .init(assignedNumber: 0x2A37),
      in: .init(assignedNumber: 0x180D),
      on: UUID()
    )
    // Feed the reservation directly so this test never starts the radio.
    let request = try #require(central.restorationRequests.values.first)
    request.sink.yield(Data([1]))
    request.sink.finish()

    // Neither task can interleave on this actor until the test suspends.
    let reader = Task { @BluetoothActor in
      var iterator = packets.makeAsyncIterator()
      return try await iterator.next(isolation: #isolation)
    }
    reader.cancel()
    await #expect(throws: CancellationError.self) { try await reader.value }
  }
}
