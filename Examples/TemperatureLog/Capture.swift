import AsyncCoreBluetooth
import CoreBluetooth
import Dispatch
import Foundation

nonisolated enum LogError: Error {
  case invalidArguments, unknownPeripheral, malformedTemperature, endedEarly
  case bluetoothUnavailable(CBManagerState)
}

private nonisolated let environment = BluetoothUUID(assignedNumber: 0x181A)
private nonisolated let temperature = BluetoothUUID(assignedNumber: 0x2A6E)

// Signed little-endian hundredths of a degree. Leave the CSV field empty
// when the sensor reports that the temperature is unknown.
private nonisolated func celsius(_ packet: Data) throws(LogError) -> String {
  guard packet.count == 2, let low = packet.first, let high = packet.last else {
    throw .malformedTemperature
  }
  let raw = Int16(bitPattern: UInt16(low) | UInt16(high) << 8)
  guard raw != .min else { return "" }
  return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), Double(raw) / 100)
}

// A redirected stdout can block. Await each write to keep row order and surface failures.
private nonisolated func writeRow(_ row: String, to output: FileHandle) async throws {
  try await withCheckedThrowingContinuation { continuation in
    DispatchQueue.global(qos: .utility).async {
      continuation.resume(with: Result { try output.write(contentsOf: Data("\(row)\n".utf8)) })
    }
  }
}

// This process owns the link. A shared recorder would accept the device
// and leave connection policy and shutdown to the owner.
@BluetoothActor
func captureTemperatures(
  from id: UUID,
  count: Int,
  using central: CentralManager,
  to output: FileHandle
) async throws {
  guard count > 0 else { throw LogError.invalidArguments }
  for await state in central.start().latestValues {
    try Task.checkCancellation()
    if state == .unknown || state == .resetting { continue }
    guard state == .poweredOn else { throw LogError.bluetoothUnavailable(state) }
    break
  }
  try Task.checkCancellation()
  guard let device = try await central.retrievePeripheral(withIdentifier: id) else { throw LogError.unknownPeripheral }
  // Cancelling the wait for connect() alone leaves the request in flight.
  defer { try? central.requestDisconnection(from: device) }
  _ = try await central.connect(device, options: .init(autoReconnect: true))
  try await writeRow("received_utc,celsius", to: output)

  var received = 0
  for try await packet in device.notifications(for: temperature, in: environment) {
    // Timestamp at consumption. A system reconnect can leave gaps in this file.
    let time = Date.now.ISO8601Format(.init(includingFractionalSeconds: true))
    try await writeRow("\(time),\(try celsius(packet))", to: output)
    received += 1
    if received == count { return }
  }
  try Task.checkCancellation()
  throw LogError.endedEarly
}
