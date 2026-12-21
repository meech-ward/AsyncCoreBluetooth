// Compile only. No executable containing this source is run.
import AsyncCoreBluetooth
import CoreBluetooth
import Foundation

@MainActor
func firstHeartRatePacket() async throws -> Data? {
  let manager = await CentralManager()
  defer { withExtendedLifetime(manager) {} }
  let serviceID = BluetoothUUID(assignedNumber: 0x180D)
  let characteristicID = BluetoothUUID(assignedNumber: 0x2A37)
  for await state in (await manager.start()).latestValues {
    try Task.checkCancellation()
    guard state == .poweredOn else { continue }
    let discoveries = try await manager.scanForPeripheralsStream(withServices: [serviceID])
    for await device in discoveries {
      await manager.stopScan()
      try Task.checkCancellation()
      let connection = try await manager.connect(device)
      let services = try await connection.discoverServices([serviceID])
      guard let heart = services.first(where: { $0.uuid == serviceID }) else { return nil }
      let measurement = try await connection.discoverCharacteristic(characteristicID, for: heart)
      let packets = measurement.packets(capacity: 16)
      try await connection.setNotifyValue(true, for: measurement)
      for try await data in packets {
        try Task.checkCancellation()
        guard connection.isCurrent else { return nil }
        return data
      }
      break
    }
    break
  }
  try Task.checkCancellation()
  return nil
}

@MainActor
func display(_ peripheral: Peripheral) -> String {
  let state = peripheral.connectionState.tracked
  return "\(peripheral.name.tracked ?? "Unnamed"): \(state.description)"
}

@MainActor
func channelInfo(_ channel: L2CAPChannel) -> (UUID, CBL2CAPPSM) {
  (channel.peerIdentifier, channel.psm)
}

@MainActor
func connectSavedDevice(_ device: Peripheral, using central: CentralManager) async throws -> Peripheral.Connection {
  try await central.connect(device, options: .init(autoReconnect: true))
}
