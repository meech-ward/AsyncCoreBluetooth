# Showing Bluetooth state in SwiftUI

Display available devices and follow updates on the main actor.

## Overview

### Give the scan a lifetime

Keep the manager in a stable owner. This screen owns a manager and scans
while it is visible. It displays the unique devices in discovery order.
A parent that owns an ongoing connection should keep the manager and pass
it to its child views instead.

```swift
import AsyncCoreBluetooth
import CoreBluetooth
import SwiftUI

@MainActor
struct BatteryBrowser: View {
  @State private var central = CentralManager()
  @State private var message: String?
  @State private var scanning = false

  var body: some View {
    VStack {
      if scanning {
        ProgressView("Looking for battery devices")
      }
      if let message { Text(message) }
      List(central.peripheralsScanned.observable) { device in
        DeviceName(device: device)
      }
    }
    .task {
      message = nil
      for await state in await central.start() {
        guard !Task.isCancelled else { return }
        guard state == .poweredOn else {
          message = "Bluetooth is unavailable"
          continue
        }
        message = nil
        do {
          let scan = try await central.scanForPeripheralsStream(
            withServices: [CBUUID(string: "180F")]
          )
          scanning = true
          defer { scanning = false }
          for await _ in scan {
            guard !Task.isCancelled else { return }
          }
        } catch is CancellationError {
          return
        } catch {
          message = error.localizedDescription
          return
        }
      }
    }
  }
}

@MainActor
private struct DeviceName: View {
  let device: Peripheral
  var body: some View {
    Text(device.name.observable ?? device.identifier.uuidString)
  }
}
```

The scan stream keeps the scan alive. SwiftUI cancels the task when the view
disappears. Cancellation while waiting for a discovery ends the streaming scan.
When implementing a Stop button, call ``CentralManager/stopScan()`` explicitly.

### Show a reading

Pass the discovered characteristic to the view. Read its latest value directly
in `body`. SwiftUI tracks each property it reads.

```swift
import AsyncCoreBluetooth
import SwiftUI

@MainActor
struct BatteryReading: View {
  let level: Characteristic

  var body: some View {
    VStack {
      if let value = level.value.observable?.first {
        Text("Battery \(value)%")
      } else {
        Text("Waiting for a reading")
      }
      if let error = level.error.observable {
        Text(error.localizedDescription)
      }
    }
  }
}
```

After reconnecting, pass the new characteristic. See <doc:AsyncObservable>
for following updates in a task.
