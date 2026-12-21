# Async Core Bluetooth

**Release candidate** · The versioned installation instructions below apply after 1.0.0 ships. To test this branch before then, clone [AsyncObservable 1.x](https://github.com/meech-ward/AsyncObservable/tree/release/1.x) into a sibling directory named `AsyncObservable`. In a temporary copy of this checkout, replace the AsyncObservable dependency in `Package.swift` with `.package(path: "../AsyncObservable")`. Keep the trailing comma and run `swift test -c release -j 2` with Xcode selected. CI uses temporary tags on the runner to test the version requirements.

**1.x** keeps the 0.3.3 Bluetooth calls and targets Swift 6. Apps using the mock directly need [a migration](MIGRATION.md#update-mock-clients).

Use Swift concurrency to scan for nearby Bluetooth Low Energy devices, connect, discover services, and exchange data. The library implements the **central** role. The remote device runs the peripheral role. [Core Bluetooth](https://developer.apple.com/documentation/corebluetooth) handles the radio, and [CoreBluetoothMock](https://github.com/nordicsemi/IOS-CoreBluetooth-Mock/tree/1.1.2) supplies both the native adapter and simulation backend.

- [Read a battery level from scan to disconnect](example-no-ui.md)
- [Migrate a client from 0.3.3](MIGRATION.md)
- [Display a device and its readings in SwiftUI](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/SwiftUIIntegration.md)
- [DocC catalog](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/AsyncCoreBluetooth.md) and [changes](CHANGELOG.md)

## Set up

The package uses Swift 6 and targets iOS 17, macOS 14, watchOS 10, tvOS 17, and visionOS 2 or newer. In Xcode, add [AsyncCoreBluetooth](https://github.com/meech-ward/AsyncCoreBluetooth.git) from `1.0.0` up to the next major version and link the `AsyncCoreBluetooth` product.

We compiled and linked clients for all five deployment targets with Apple Swift 6.4. The 1.x radio tests ran on a Mac with an ESP32-C6. The Mac test suite also ran with Apple Swift 6.3.3. Earlier compilers and the oldest declared OS versions remain unverified.

In SwiftPM add `.package(url: "https://github.com/meech-ward/AsyncCoreBluetooth.git", from: "1.0.0")` and link `.product(name: "AsyncCoreBluetooth", package: "AsyncCoreBluetooth")` in your target. The package uses AsyncObservable 1.x, requires Nordic 1.1.2, and accepts Swift Collections 1.x starting at 1.1.6. [Check your existing requirements](MIGRATION.md) before upgrading.

Provide a meaningful `NSBluetoothAlwaysUsageDescription` in the app and enable Bluetooth access for a sandboxed Mac app. See [Apple’s Bluetooth privacy key](https://developer.apple.com/documentation/bundleresources/information-property-list/nsbluetoothalwaysusagedescription). Start Bluetooth when the user needs it. The simulator selects the mock backend. Tests can request it explicitly with `CentralManager(forceMock: true)`.

## Start with the operation

Once connected, an explicit read returns a value or throws. A missing value in a cache means there has been no successful reading for that handle yet.

```swift
import AsyncCoreBluetooth
import CoreBluetooth

func readBattery(from device: Peripheral) async throws -> Data {
  let service = try await device.discoverService(CBUUID(string: "180F"))
  let level = try await device.discoverCharacteristic(CBUUID(string: "2A19"), for: service)
  return try await device.readValue(for: level)
}
```

Keep one `CentralManager` alive for the session. Iterate `await central.start()` until `.poweredOn`. After a power loss, wait for the next `.poweredOn` before issuing new commands, including those for restored devices. Start a filtered scan, stop it after selecting a device and wait for `.connected` from `await central.connect(device)`. Cancelling a connection observer leaves the connection alive. Call `await central.cancelPeripheralConnection(device)` to disconnect. Use the same manager for the device's entire session.

## Choose which values you need

| Need | API | Delivery |
| --- | --- | --- |
| Read the most recent success | `await level.value.current` | Optional snapshot. A failed read preserves the previous value. |
| Render it in SwiftUI | `level.value.observable` | Reads the latest snapshot on the main actor. SwiftUI can combine several changes into one refresh. |
| Replay state and follow it | `await device.connectionState.stream` | Each access creates an independent subscription with current state followed by changes. |
| Follow a characteristic | `await level.value.stream` | The cached value if present, then successful updates including repeated bytes. Disconnecting can leave this stream waiting. |

The radio runs on a private serial queue by default. The mock uses the main queue for its timers by default. Pass `queue:` to set a target explicitly. Read `level.value.observable` directly from a main-actor SwiftUI view. From another actor use `let reading = await level.value` once, then read `reading.current` and `reading.stream` synchronously. Stop readers you no longer need. Legacy state streams buffer without a size limit.

## Choose the write size

Query the connected peripheral using the mode you intend to send. The two answers can differ. [Core Bluetooth gives you the number of data bytes for that write](https://developer.apple.com/documentation/corebluetooth/cbperipheral/maximumwritevaluelength(for:)). Use this count directly. There is no extra header to subtract. It does not tell you the negotiated ATT MTU.

```swift
func writeLimits(on device: Peripheral) async -> (acknowledged: Int, command: Int) {
  let acknowledged = await device.maximumWriteValueLength(for: .withResponse)
  let command = await device.maximumWriteValueLength(for: .withoutResponse)
  return (acknowledged, command)
}
```

| If the characteristic supports | Use | What happens |
| --- | --- | --- |
| `.write` | `try await device.writeValueWithResponse(data, for: field)` | Waits for the write response. A rejected write throws. |
| `.writeWithoutResponse` | `await device.writeValueWithoutResponse(data, for: field)` | Queues until the radio has room. No device acknowledgement. Local rejections for a live, owned field update `field.error`. |

The queue holds up to 256 pending commands per peripheral. Split a larger value only if the device protocol defines how to put the pieces back together.

## Discover characteristics separately

Two discoveries on the same live service preserve the first handle. You can also use `discoverCharacteristics(_:for:)` to fetch both in a single call.

```swift
func startHeartRate(on device: Peripheral) async throws -> Characteristic {
  let service = try await device.discoverService(CBUUID(string: "180D"))
  let measurement = try await device.discoverCharacteristic(CBUUID(string: "2A37"), for: service)
  _ = try await device.discoverCharacteristic(CBUUID(string: "2A39"), for: service)
  _ = try await device.setNotifyValue(true, for: measurement)
  return measurement
}
```

That example assumes the device exposes both fields. Follow `await measurement.value.stream` for its cached reading and updates. To collect every update from the start, get the stream before enabling notifications. Have the session owner disable notifications when finished. Watch `device.connectionState.stream` separately. On disconnect, cancel the reader even if you still hold the characteristic. Waiting for the value stream to end can stall reconnection. After reconnecting, rediscover the characteristic, start a new reader and enable notifications again. A successful disable returns `false`, the confirmed setting.

Apple delivers [reads and notifications through one callback](https://developer.apple.com/documentation/corebluetooth/cbperipheraldelegate/peripheral%28_%3Adidupdatevaluefor%3Aerror%3A%29-1xyna). A read while subscribed to the same characteristic throws `PeripheralOperationError.readWhileNotifying`. Finish pending reads before changing notification state. If an outside subscription change interrupts a read, later reads can throw `.ambiguousRead` until reconnect. Raw delegate access is an escape hatch. Issuing competing commands or replacing delegates defeats request matching.

## Session rules

- **Discovery.** The singular helpers and UUID dictionaries use the first matching instance. For repeated UUIDs, use `discoverServiceInstances` and `discoverCharacteristicInstances`. Keep the returned handles. Discover fresh handles after service invalidation or reconnect.
- **RSSI.** While scanning, the central delegate receives `rssi` in `centralManager(_:didDiscover:advertisementData:rssi:)`. On a connected device, `try await device.readRSSI()` requests a fresh reading. Follow `await device.rssi.stream` for results of those requests.
- **Connection retries.** Wait for `.disconnected` or `.failedToConnect` before retrying. The first terminal result wins. The manager ignores outcomes already captured before the retry started. Core Bluetooth supplies no attempt identifier for an old callback first delivered after a retry begins. Explicit cancellation takes precedence over a simultaneous automatic reconnect. The legacy delegate still receives the framework's original flags.
- **Cancellation.** Cancelling a waiter releases it. An issued command can still take effect. A late reply must be consumed before another command sharing that callback can start. Set application deadlines and disconnect if a device stops replying. Disconnect fails outstanding operations.
- **Callback overflow.** The peripheral accepts up to 4,096 pending callbacks. After `.callbackOverflow`, the link can still report `.connected` even though the session can no longer process commands. Call `cancelPeripheralConnection`, wait for `.disconnected` or `.failedToConnect`, then connect and rediscover. Calling `connect` on the existing link only subscribes to its state.
- **Scan pressure.** The scan stream keeps the newest 64 elements. The central can also drop advertisements when 256 are already queued. Ending the scan frees its queued advertisement slots immediately. `peripheralsScanned.current` holds unique accepted devices for the current or most recent scan.
- **Restoration.** Pass a delegate and restoration options to the initializer. Record identifiers in `willRestoreState`, wait for `.poweredOn` and retrieve the devices through the same manager. Rediscover their services.

## Adapter limits

The original `discoverIncludedServices(_:for:)` is a compatibility placeholder and does nothing. `Descriptor` still names a raw `CBMDescriptor`. Use `withCBPeripheral` and the existing delegate for operations outside this API. Keep the library's underlying delegate installed.

For a simulated service with no children, pass `includedServices: []` and `characteristics: []` explicitly. The pinned mock can omit a discovery callback entirely when the corresponding list is nil. For a device shared by multiple simulated apps, configure retrieval and provide a delegate that supports other clients remaining connected.

## Verify

From this folder, run `swift test -c release -j 2`. The suite uses simulated devices. The examples in this folder target Apple Swift 6.4.
