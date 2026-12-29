import AsyncCoreBluetooth
import AsyncObservable
import SwiftUI

@MainActor
struct SignalView: View {
  let device: Peripheral
  @State private var message: String?

  var body: some View {
    VStack {
      Text(device.name.observable ?? device.identifier.uuidString)
      Text(device.connectionState.observable.description)
      if let rssi = device.rssi.observable { Text("\(rssi) dBm") }
      if let message { Text(message) }
    }
    .task(id: ObjectIdentifier(device)) {
      message = nil
      do {
        _ = try await device.readRSSI()
      } catch {
        guard !Task.isCancelled else { return }
        message = error.localizedDescription
      }
    }
  }
}
