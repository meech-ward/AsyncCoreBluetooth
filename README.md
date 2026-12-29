# AsyncCoreBluetooth

**Release candidate** · The versioned installation instructions below apply after 2.0.0 ships. To try this branch, clone [AsyncObservable 2.x](https://github.com/meech-ward/AsyncObservable/tree/release/2.x) beside it as `AsyncObservable`. In a temporary copy, use `.package(path: "../AsyncObservable")` for that dependency in `Package.swift`.

I want to connect to a device, ask it for a value, and get that value back in the same function. With AsyncCoreBluetooth, you can do that without coordinating two delegates. For continuous measurements, one loop can follow the device across system reconnects.

**2.x requires Swift 6.4 and uses Apple’s Core Bluetooth directly.** Keep [1.x](https://github.com/meech-ward/AsyncCoreBluetooth/tree/release/1.x) if you need iOS 17 or Nordic’s simulated peripherals. [Moving from 0.3.3 or 1.x](MIGRATION.md) · [Changes](CHANGELOG.md)

## Read a heart rate monitor

Keep one `CentralManager` in your app or session. Once you’ve [found a monitor](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Scanning.md), pass the selected device and that manager to the recorder.

```swift
import AsyncCoreBluetooth
import Foundation

func recordHeartRate(
  from device: Peripheral,
  using central: CentralManager,
  save: @Sendable (Data) async throws -> Void
) async throws {
  let heartRate = BluetoothUUID(assignedNumber: 0x180D)
  let measurement = BluetoothUUID(assignedNumber: 0x2A37)

  _ = try await central.connect(device, options: .init(autoReconnect: true))
  for try await packet in device.notifications(for: measurement, in: heartRate) {
    try await save(packet)
  }
}
```

The loop discovers the characteristic and turns on notifications. If the system reconnects, it finds the replacement and resumes. Readings sent during the gap can be lost. [Decode the packets](Examples/HeartRate.swift) or [follow a full workout](Examples/Workout/).

**Who turns notifications on?** Let the loop do it when you want readings for as long as you listen. If the user controls a toggle, use `connection.setNotifyValue(_:for:)`. [Register a packet reader](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Notifications.md) before enabling the switch.

## Read once

For a monitor with the standard Battery Service, ask for its charge level on the current connection.

```swift
let connection = try await central.connect(device)
let service = try await connection.discoverService(BluetoothUUID(assignedNumber: 0x180F))
let level = try await connection.discoverCharacteristic(
  BluetoothUUID(assignedNumber: 0x2A19), for: service
)
let batteryPercent = try await connection.readValue(for: level).first
```

A connection represents one session. After reconnecting, discover fresh services and characteristics. Commands are never replayed.

**A connection attempt has no built-in timeout.** Cancelling your wait can leave the request running. If you own the connection and want to give up, call `try await central.requestDisconnection(from: device)`. That affects every screen sharing this manager and device.

## Choose the delivery you need

| I want to… | Use |
| --- | --- |
| Read the current connection state | `device.connectionState.current` |
| Show it in a SwiftUI view | `device.connectionState.tracked` |
| Follow the newest state and skip intermediate changes | `device.connectionState.latestValues` |
| Record each published connection phase | `await device.connectionTransitions()` |
| Ask the device for a fresh signal reading | `try await connection.readRSSI()` |
| Collect future signal readings, including repeats | `await device.rssiReadings()` |
| Observe future manager events | `await central.events()` before `start()` for launch events |

`latestValues` samples the current state on the first pull. Event readers have separate buffers of 64 items by default. A reader that falls behind drains its queued events and then gets an overflow error.

## Package and host app

The [package](Package.swift) targets iOS 18, macOS 15, watchOS 11, tvOS 18 and visionOS 2. Add it to the app in Xcode or use these entries in the package and target dependency lists.

```swift
.package(url: "https://github.com/meech-ward/AsyncCoreBluetooth.git", from: "2.0.0")
```

```swift
.product(name: "AsyncCoreBluetooth", package: "AsyncCoreBluetooth")
```

Import `AsyncCoreBluetooth`. You can use state, events and notifications without enabling macros. If you also depend directly on AsyncObservable, upgrade [both requirements together](MIGRATION.md#upgrade-the-package-graph-together).

- Tell people why the app needs Bluetooth with `NSBluetoothAlwaysUsageDescription` in Info.plist. Enable Bluetooth hardware access for a sandboxed Mac app.
- For background central work on iOS, enable the Bluetooth LE accessories background mode (`bluetooth-central`). [Background scanning](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Scanning.md) has additional restrictions.
- Test the radio on a physical device. The [examples](Examples/README.md) include a Mac app and a CSV logger.

## Guides

- [Find nearby devices or record broadcasts](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Scanning.md)
- [Share a connection, reconnect or stop waiting](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Connections.md)
- [Listen for measurements and match command replies](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Notifications.md)
- [Choose a write mode and send in order](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Writing.md)
- [Restore a subscription when iOS relaunches the app](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Restoration.md)
- [Use native Core Bluetooth and L2CAP through AsyncCoreBluetoothInterop](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/NativeAccess.md)
