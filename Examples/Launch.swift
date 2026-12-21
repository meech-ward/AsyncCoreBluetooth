import AsyncCoreBluetooth
import CoreBluetooth
import Foundation

// One saved subscription. The caller retains the returned central throughout
// consumption and chooses what to do on a cold launch or an interrupted stream.
func launchMonitor(
  savedDevice: UUID,
  service: BluetoothUUID,
  reading: BluetoothUUID
) async throws -> (CentralManager, some AsyncSequence<Data, any Error> & Sendable) {
  let central = await CentralManager(options: [CBCentralManagerOptionRestoreIdentifierKey: "room.monitor"])
  let packets = try await central.restoredNotifications(for: reading, in: service, on: savedDevice)
  await central.start()
  return (central, packets)
}
