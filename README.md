# AsyncCoreBluetooth 1.x

**Release candidate** · The versioned installation instructions below apply after 1.0.0 ships. [Try the branch with local packages](MIGRATION.md#try-the-1x-branch).

Scan, connect and read a Bluetooth Low Energy device in one Swift function. AsyncCoreBluetooth handles the central and peripheral delegates for you.

**Upgrading from 0.3.3 or supporting iOS 17?** Use 1.x and [check the migration notes](MIGRATION.md). For a new app using Swift 6.4 on iOS 18 or later, I'd start with [2.x](https://github.com/meech-ward/AsyncCoreBluetooth/tree/release/2.x). Stay on 1.x if you need the simulator's mock devices.

## Read a battery level

This finds the first device advertising the standard Battery Service (`180F`), connects, reads Battery Level (`2A19`) and requests a disconnect. If several devices can match, let the user pick one.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import CoreBluetooth
import CoreBluetoothMock

func readBatteryLevel() async throws -> UInt8? {
  let central = CentralManager()
  let serviceID = CBUUID(string: "180F")
  let ready = await central.start().first { @Sendable in
    $0 != .unknown && $0 != .resetting
  }
  try Task.checkCancellation()
  guard ready == .poweredOn else { return nil }

  let scan = try await central.scanForPeripheralsStream(withServices: [serviceID])
  let nearby = await scan.first { @Sendable _ in true }
  await central.stopScan()
  try Task.checkCancellation()
  guard let device = nearby else { return nil }

  let connection = await central.connect(device)
  let percentage: UInt8?
  do {
    let state = await connection.first { @Sendable in $0 != .connecting }
    try Task.checkCancellation()
    if case .failedToConnect(let error) = state { throw error }
    if case .disconnected(let error?) = state { throw error }
    guard state == .connected else { return nil }

    let service = try await device.discoverService(serviceID)
    let level = try await device.discoverCharacteristic(CBUUID(string: "2A19"), for: service)
    let data = try await device.readValue(for: level)
    percentage = data.count == 1 ? data.first : nil
  } catch {
    await central.cancelPeripheralConnection(device)
    throw error
  }
  await central.cancelPeripheralConnection(device)
  guard let percentage, percentage <= 100 else { return nil }
  return percentage
}
```

The function returns `nil` if Bluetooth is unavailable, the scan or connection ends without an error, or the payload isn't a percentage. A failed connection or read throws. [See a version with separate errors for missing or invalid readings](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/AsyncCoreBluetoothSample.md).

The scan can wait indefinitely. Core Bluetooth also gives connection attempts **no timeout**. Cancelling the waiting task alone leaves an attempt active. This function owns the connection, so it calls `cancelPeripheralConnection` on cancellation too. In an app, keep a shared manager alive for as long as you use its devices.

Two imports are easy to miss in a new Xcode project. `AsyncObservable` defines the stream and observation members. `CoreBluetoothMock` defines Bluetooth states like `.poweredOn` even when you use a real radio. Both come with the package.

## Show nearby devices

SwiftUI reads the latest value through `observable`. Pass in the manager that started the scan.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import SwiftUI

struct DeviceList: View {
  let central: CentralManager

  var body: some View {
    List(central.peripheralsScanned.observable) { device in
      LabeledContent(
        device.name.observable ?? "Unnamed",
        value: device.connectionState.observable.description
      )
    }
  }
}
```

| What you want | Call |
| --- | --- |
| Show a reading in a view | `level.value.observable` |
| Read the last successful value, or nil before the first | `await level.value.current` |
| Follow the cached value and future updates, including repeats | `for await data in await level.value.stream` |
| Ask the device for a new value | `try await device.readValue(for: level)` |

On the main actor, `level.value` needs no `await`. From another actor, get the handle once with `let reading = await level.value`. Both `reading.current` and `reading.stream` are then synchronous.

## Discover characteristics separately

Discovering a second characteristic on the same live service keeps the first handle usable. Here a monitor supports both measurements and a control point.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import CoreBluetooth

nonisolated func followHeartRate(on device: Peripheral) async throws {
  let service = try await device.discoverService(CBUUID(string: "180D"))
  let measurement = try await device.discoverCharacteristic(CBUUID(string: "2A37"), for: service)
  _ = try await device.discoverCharacteristic(CBUUID(string: "2A39"), for: service)

  let readings = await measurement.value.stream
  guard try await device.setNotifyValue(true, for: measurement) else { return }
  for await packet in readings {
    try Task.checkCancellation()
    print("Received \(packet.count) bytes")
  }
  try Task.checkCancellation()
}
```

Get the stream before enabling notifications to catch the first update. A cached reading may replay first. **Disconnecting can leave the loop waiting.** Have the session owner follow `device.connectionState.stream` and cancel the reader when the device disconnects. If you stop listening while still connected, disable notifications when the last reader leaves.

## Choose the write size

Ask for the [maximum payload](https://developer.apple.com/documentation/corebluetooth/cbperipheral/maximumwritevaluelength%28for%3A%29) for the mode you intend to use. The answers can differ. Use the byte count directly. There's no extra header to subtract.

```swift
import AsyncCoreBluetooth
import CoreBluetooth

func writeLimits(on device: Peripheral) async -> (acknowledged: Int, command: Int) {
  let acknowledged = await device.maximumWriteValueLength(for: .withResponse)
  let command = await device.maximumWriteValueLength(for: .withoutResponse)
  return (acknowledged, command)
}
```

| Characteristic property | Call | What you learn |
| --- | --- | --- |
| `.write` | `try await device.writeValueWithResponse(data, for: field)` | Waits for the write response. A rejection throws. |
| `.writeWithoutResponse` | `await device.writeValueWithoutResponse(data, for: field)` | No device acknowledgement. Local rejections for a live, owned field update `field.error`. |

Up to 256 commands without response can wait for room per device. If the effect matters, check the device's own reply. Split a larger message only if its protocol defines how to reassemble it.

## Session rules

- Discover fresh services and characteristics after reconnecting or invalidation. For repeated UUIDs, use the [instance methods](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Extensions/Peripheral.md#discover-an-instance).
- Finish reads before enabling notifications. Apple delivers both through one callback, so reading a notifying characteristic throws `.readWhileNotifying`.
- Cancelling a wait cannot undo a command already sent. Before retrying a connection, wait for `.disconnected` **or** `.failedToConnect`. [Handling errors](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/ErrorHandling.md)
- A streaming scan keeps the newest 64 pending results. Use `peripheralsScanned` for a unique list. [Background scanning and restoration](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Extensions/CentralManager.md)

## Install

In Xcode, add [AsyncCoreBluetooth](https://github.com/meech-ward/AsyncCoreBluetooth.git) from 1.0.0 up to the next major version and link the `AsyncCoreBluetooth` product. In SwiftPM, use these entries in your package and target dependencies.

```swift
.package(url: "https://github.com/meech-ward/AsyncCoreBluetooth.git", from: "1.0.0")
```

```swift
.product(name: "AsyncCoreBluetooth", package: "AsyncCoreBluetooth")
```

Add [`NSBluetoothAlwaysUsageDescription`](https://developer.apple.com/documentation/bundleresources/information-property-list/nsbluetoothalwaysusagedescription) to your app's Info.plist. Enable Bluetooth under App Sandbox for a sandboxed Mac app. If you also depend directly on AsyncObservable, use 1.x for both packages.

The package targets Swift 6, iOS 17, macOS 14, watchOS 10, tvOS 17 and visionOS 2. Clients linked for all five with Apple Swift 6.4. The Mac suite also ran with Apple Swift 6.3.3. Earlier compilers and the oldest OS versions remain unverified.

## Test without a device

The simulator uses [Nordic's CoreBluetoothMock](https://github.com/nordicsemi/IOS-CoreBluetooth-Mock/tree/1.1.2). Use `CentralManager(forceMock: true)` to request it in tests. Run `swift test -c release -j 2` from the package directory. Check the [mock migration](MIGRATION.md#update-mock-clients) if you depend on the old fork.

[SwiftUI examples](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/SwiftUIIntegration.md) · [DocC guides](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/AsyncCoreBluetooth.md) · [Changes](CHANGELOG.md)
