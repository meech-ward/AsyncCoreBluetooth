// Client-side display and command examples. Compile only.
import AsyncCoreBluetooth
import CoreBluetooth
import Foundation
import SwiftUI

@MainActor struct DeviceInspector: View {
  let central: CentralManager
  let device: Peripheral
  let service: Service
  let attribute: Characteristic
  let descriptor: Descriptor

  var body: some View {
    let state = device.connectionState.tracked
    let counts = central.peripheralsScanned.tracked.count
    let title = device.name.tracked ?? "Unnamed device"
    List {
      Section("Radio") {
        Text(central.bleState.tracked == .poweredOn ? "Powered on" : "Unavailable")
        Text(central.isScanning.tracked ? "Scanning" : "Idle")
        Text("Discovered \(counts)")
        if let restored = central.restoredState.tracked {
          Text("Restored \(restored.peripherals.count)")
        }
      }
      Section(title) {
        Text(state.description)
        if let rssi = device.rssi.tracked { Text("RSSI \(rssi) dBm") }
        if let services = device.services.tracked { Text("Services \(services.count)") }
        if let included = service.includedServices.tracked { Text("Included \(included.count)") }
        if let items = service.characteristics.tracked { Text("Characteristics \(items.count)") }
      }
      Section(attribute.uuid.uuidString) {
        Text(attribute.isNotifying.tracked ? "Updates on" : "Updates off")
        if let bytes = attribute.value.tracked { Text("Bytes \(bytes.count)") }
        if let error = attribute.error.tracked { Text(error.localizedDescription) }
        if let items = attribute.descriptors.tracked { Text("Descriptors \(items.count)") }
        if let value = descriptor.value.tracked { Text(String(describing: value)) }
        if let error = descriptor.error.tracked { Text(error.localizedDescription) }
      }
    }
  }
}

nonisolated func submit(
  _ chunks: [Data],
  to attribute: Characteristic,
  on connection: Peripheral.Connection
) async throws {
  for chunk in chunks {
    try Task.checkCancellation()
    try await connection.writeValueWithoutResponse(chunk, for: attribute)
  }
}

nonisolated func monitor(
  _ central: CentralManager,
  record: @Sendable (CentralEvent) async throws -> Void
) async throws {
  try Task.checkCancellation()
  let events = await central.events(capacity: 128)
  await central.start()
  for try await event in events {
    try Task.checkCancellation()
    try await record(event)
  }
  try Task.checkCancellation()
}
