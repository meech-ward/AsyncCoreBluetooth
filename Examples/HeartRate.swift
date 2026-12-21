import AsyncCoreBluetooth
import Foundation

private nonisolated let heartRateService = BluetoothUUID(assignedNumber: 0x180D)
private nonisolated let heartRateMeasurement = BluetoothUUID(assignedNumber: 0x2A37)

// The app retains the powered-on manager and decides when to disconnect.
// Capture every delivered packet, including repeats. Outages can leave gaps.
// Pass nil to accept an inherited link. Its reconnect policy is unknown.
nonisolated func recordWorkout(
  from device: Peripheral,
  using central: CentralManager,
  options: ConnectionOptions? = .init(autoReconnect: true),
  append: @Sendable (Data) async throws -> Void
) async throws {
  _ = try await central.connect(device, options: options)
  for try await packet in device.notifications(for: heartRateMeasurement, in: heartRateService) {
    try Task.checkCancellation()
    try await append(packet)
  }
}

// A chart can join midway through the workout. Closing it cancels only this task.
@MainActor
func plotHeartRate(from device: Peripheral, plot: (Int) -> Void) async throws {
  for try await packet in device.notifications(for: heartRateMeasurement, in: heartRateService) {
    try Task.checkCancellation()
    plot(try beatsPerMinute(packet))
  }
}

private nonisolated enum MeasurementError: Error { case truncated }

private nonisolated func beatsPerMinute(_ packet: Data) throws(MeasurementError) -> Int {
  var bytes = packet.makeIterator()
  guard let flags = bytes.next(), let low = bytes.next() else { throw .truncated }
  if flags & 1 == 0 { return Int(low) }
  guard let high = bytes.next() else { throw .truncated }
  return Int(low) | Int(high) << 8
}
