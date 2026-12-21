import Foundation
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  struct ReadCharacteristicTests {
    @Test("Read returns bytes and updates the cached value", arguments: 0...20)
    func read(count: Int) async throws {
      let connection = try await TestConnection()
      let expected = Data(repeating: 0x42, count: count)
      connection.delegate.readData = expected
      let result = try await connection.device.readValue(for: connection.characteristic)
      #expect(result == expected)
      #expect(await connection.characteristic.value.current == expected)
    }

    @Test("Every concurrent read on the same handle completes")
    func simultaneousReads() async throws {
      let connection = try await TestConnection()
      let device = connection.device
      let characteristic = connection.characteristic
      let expected = Data("same payload".utf8)
      connection.delegate.readData = expected
      var values = [Data]()
      try await withThrowingTaskGroup(of: Data.self) { group in
        for _ in 0..<10 {
          group.addTask { try await device.readValue(for: characteristic) }
        }
        for try await data in group { values.append(data) }
      }
      #expect(values == Array(repeating: expected, count: 10))
    }
  }
}
