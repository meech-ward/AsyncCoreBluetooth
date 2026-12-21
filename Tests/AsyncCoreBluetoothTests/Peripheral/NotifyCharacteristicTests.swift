import Foundation
import Testing

@testable import AsyncCoreBluetooth
@testable @preconcurrency import CoreBluetoothMock

extension BluetoothTests {
  struct NotifyCharacteristicTests {
    @Test("Notification state follows confirmations")
    func toggle() async throws {
      let connection = try await TestConnection()
      let device = connection.device
      let source = connection.characteristic
      #expect(await source.isNotifying.current == false)
      let enabled = try await device.setNotifyValue(true, for: source)
      #expect(enabled)
      #expect(await source.isNotifying.current)
      let disabled = try await device.setNotifyValue(false, for: source)
      #expect(!disabled)
      #expect(!(await source.isNotifying.current))
    }

    @Test(
      "The value stream forwards successful callbacks with or without a subscription",
      arguments: [false, true]
    )
    func receiveValue(notifying: Bool) async throws {
      let connection = try await TestConnection()
      let source = connection.characteristic
      if notifying { _ = try await connection.device.setNotifyValue(true, for: source) }
      let stream = await source.value.stream
      let expected = Data([0x41, 0x42])
      try await emit([expected], to: connection)
      let first = await stream.first(where: { _ in true })
      #expect(first == expected)
      #expect(await source.value.current == expected)
    }

    @Test("Callbacks preserve payload, ordering and duplicates while the executor is busy")
    func burst() async throws {
      let connection = try await TestConnection()
      let source = connection.characteristic
      _ = try await connection.device.setNotifyValue(true, for: source)
      try await emit([Data([66])], to: connection)
      let trace = [1, 1, 2, 3, 3, 1, 2, 4, 4, 4, 3, 2, 2, 1, 5, 6, 6, 5, 7, 7]
        .map { Data([UInt8($0)]) }
      let values = await source.value.stream
      try await emit(trace, to: connection)
      var cached = [Data]()
      for await value in values.prefix(trace.count + 1) { cached.append(value) }
      #expect(cached == [Data([66])] + trace)
      #expect(await source.value.current == trace.last)
    }

    @Test("An error preserves the previous value and the next success clears the error")
    func recover() async throws {
      let connection = try await TestConnection()
      let source = connection.characteristic
      _ = try await connection.device.setNotifyValue(true, for: source)
      let good = Data([7])
      try await emit([good], to: connection)
      let errors = await source.error.stream
      try await emit([Data([99])], to: connection, error: CharacteristicError.unableToFindCharacteristics)
      let issue = await errors.dropFirst().first(where: { _ in true })
      #expect(issue as? CharacteristicError == .unableToFindCharacteristics)
      #expect(await source.value.current == good)
      try await emit([Data()], to: connection)
      #expect(await source.value.current == Data())
      #expect(await source.error.current == nil)
    }

    // Use the real delegate boundary, including synchronous value capture. Keeping
    // the whole burst in one invocation prevents a later actor read from succeeding by chance.
    private func emit(_ trace: [Data], to connection: TestConnection, error: Error? = nil) async throws {
      let raw = await connection.characteristic.characteristic
      let sent = await connection.device.withCBPeripheral { @Sendable device in
        guard let delegate = device.delegate else { return false }
        for bytes in trace {
          raw.value = bytes
          delegate.peripheral(device, didUpdateValueFor: raw, error: error)
        }
        return true
      }
      try #require(sent)
      await connection.device.flushCallbacks()
    }
  }
}
