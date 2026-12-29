import AsyncCoreBluetooth
import AsyncObservable
import SwiftUI

@MainActor
struct BatteryScreen: View {
  @State private var device: Peripheral?
  @State private var message = "Looking for a device"

  var body: some View {
    VStack {
      if let device {
        SignalView(device: device)
      } else {
        Text(message)
      }
    }
    .task {
      let finder = DeviceFinder()
      message = "Looking for a device"
      device = nil
      do {
        guard let selected = try await finder.connectedBattery() else {
          guard !Task.isCancelled else { return }
          message = "Couldn’t connect. Check Bluetooth access."
          return
        }
        if !Task.isCancelled {
          device = selected
          for await state in selected.connectionState.stream {
            guard state == .connected, !Task.isCancelled else { break }
          }
        }
        await finder.disconnect(selected)
        guard !Task.isCancelled else { return }
        device = nil
        message = "Disconnected"
      } catch {
        guard !Task.isCancelled else { return }
        message = error.localizedDescription
      }
    }
  }
}
