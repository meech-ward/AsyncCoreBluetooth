import Foundation
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  struct WriteCharacteristicTests {
    @Test("Write with response reaches the peripheral", arguments: 1...20)
    func acknowledgedWrite(count: Int) async throws {
      let connection = try await TestConnection()
      let value = Data(repeating: 0xAA, count: count)
      try await connection.device.writeValueWithResponse(value, for: connection.characteristic)
      #expect(connection.delegate.writeData == value)
    }

    @Test("Write without response reaches the peripheral", arguments: 1...4)
    func writeCommand(count: Int) async throws {
      let connection = try await TestConnection()
      let value = Data(repeating: 0xBB, count: count)
      await connection.device.writeValueWithoutResponse(value, for: connection.characteristic)
      let sent = await connection.delegate.commands.first(where: { _ in true })
      #expect(sent == value)
    }

    @Test("A sliced acknowledged write reaches the mock at index zero")
    func acknowledgedSlice() async throws {
      let connection = try await TestConnection()
      let payload = Data([0xFF, 1]).dropFirst()
      try await connection.device.writeValueWithResponse(payload, for: connection.characteristic)
      let received = try #require(connection.delegate.writeData)
      #expect(received == Data([1]))
      #expect(received.startIndex == 0)
    }

    @Test("A command can be a slice of a larger message")
    func commandSlice() async throws {
      let connection = try await TestConnection()
      let payload = Data([0xFF, 1, 2, 3]).dropFirst()
      await connection.device.writeValueWithoutResponse(payload, for: connection.characteristic)
      let sent = await connection.delegate.commands.first(where: { _ in true })
      #expect(sent == Data([1, 2, 3]))
    }

    @Test("Writes respect the outgoing command buffer")
    func waitForCapacity() async throws {
      let connection = try await TestConnection()
      let values = (0..<32).map { Data([UInt8($0)]) }
      for value in values {
        await connection.device.writeValueWithoutResponse(value, for: connection.characteristic)
      }
      var received = [Data]()
      for await value in connection.delegate.commands.prefix(values.count) { received.append(value) }
      #expect(received == values)
    }
  }
}
