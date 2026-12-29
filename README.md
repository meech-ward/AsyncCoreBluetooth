# AsyncCoreBluetooth

**Release candidate** · The versioned installation instructions below apply after 2.0.0 ships. To test this branch before then, clone [AsyncObservable 2.x](https://github.com/meech-ward/AsyncObservable/tree/release/2.x) into a sibling directory named `AsyncObservable`. In a temporary copy of this checkout, replace the AsyncObservable dependency in `Package.swift` with `.package(path: "../AsyncObservable")`. Keep the trailing comma and run `swift test -c release -j 2` with Xcode selected. CI uses temporary tags on the runner to test the version requirements.

Use Apple's Core Bluetooth central role from Swift 6.4. Await a connection or a read, observe the latest value in a view, or iterate packets as they arrive. The library serializes Core Bluetooth calls and callbacks on `BluetoothActor`. You choose where to process the data.

**Swift 6.4 · 2.0** · [Migrating from 0.x or 1.x](MIGRATION.md) · [Changes](CHANGELOG.md) · [Examples](Examples/)

## Read a heart rate monitor

This example finds the first device advertising the heart rate service, stops its scan, connects and receives raw measurements. In an app with several monitors, let the user pick a device. Keep one central alive for as long as you use its devices.

```swift
import AsyncCoreBluetooth
import CoreBluetooth
import Foundation

@BluetoothActor
func firstDevice(advertising service: BluetoothUUID, using central: CentralManager) async throws -> Peripheral? {
  for await state in central.start().latestValues {
    try Task.checkCancellation()
    if state == .unknown || state == .resetting { continue }
    guard state == .poweredOn else { throw CentralManagerError.notPoweredOn }

    let scan = try central.scanForAdvertisements(withServices: [service])
    defer { scan.stop() }
    for try await report in scan {
      try Task.checkCancellation()
      return report.peripheral
    }
    break
  }
  try Task.checkCancellation()
  return nil
}

func recordHeartRate(save: @Sendable (Data) async throws -> Void) async throws {
  let central = await CentralManager()
  defer { withExtendedLifetime(central) {} }
  let service = BluetoothUUID(assignedNumber: 0x180D)
  let measurement = BluetoothUUID(assignedNumber: 0x2A37)
  guard let device = try await firstDevice(advertising: service, using: central) else { return }

  _ = try await central.connect(device, options: .init(autoReconnect: true))
  for try await packet in device.notifications(for: measurement, in: service) {
    try await save(packet)
  }
}
```

Call `try await recordHeartRate { packet in print(packet.count) }` from a task you can cancel. This function owns a dedicated central and keeps it alive until recording ends. The scan can wait indefinitely.

In a multi-window app, create one central above the windows. [Nearby’s ApplicationSession](https://github.com/meech-ward/AsyncCoreBluetoothExample/blob/release/2.x/Sources/NearbyScreens/ApplicationSession.swift) creates it once from a shared task. Read `central.bleState.tracked` in a view to distinguish powered off, unauthorized and unsupported states. Ending one loop releases that reader. To end the shared connection, its owner calls `try await central.requestDisconnection(from: device)`. See the [heart rate decoder](Examples/HeartRate.swift) and [workout model](Examples/Workout/WorkoutModel.swift) for separate recording and display lifetimes.

## Package and host app

The [manifest](Package.swift) requires Swift 6.4 and declares iOS 18, macOS 15, watchOS 11, tvOS 18 and visionOS 2. The package uses AsyncObservable and AsyncEvents internally. Clients can use the Bluetooth API with just `import AsyncCoreBluetooth` and the SDK modules they reference.

We compiled and linked clients for all five Apple targets with Xcode 27.1. Physical radio tests used a Mac, an iPhone Air and an ESP32-C6 peripheral. Verify Bluetooth behavior on the oldest OS and hardware you support.

For the tagged release, add `.package(url: "https://github.com/meech-ward/AsyncCoreBluetooth.git", from: "2.0.0")` to your package dependencies and `.product(name: "AsyncCoreBluetooth", package: "AsyncCoreBluetooth")` to the consuming target.

The Bluetooth package uses the plain state and event products. Add the optional `Macros` trait to your own AsyncObservable dependency if you want to declare publishers using `@StateFeed` or `@Events`.

Add `NSBluetoothAlwaysUsageDescription` to the host app with a reason your users will recognize. For a sandboxed Mac app, enable Bluetooth hardware access. For iOS background central work, enable the Bluetooth LE accessories background mode (`bluetooth-central`). The app controls when to start Bluetooth and request access.

## Choose the delivery you need

| Need | Use | Delivery |
| --- | --- | --- |
| Read cached state once | `device.rssi.current` | Synchronous on any actor. No radio request. |
| Show state in SwiftUI | `device.connectionState.tracked` | Current value on MainActor with Observation tracking. |
| Follow the latest state | `device.connectionState.latestValues` | Samples current on first pull. Can skip intermediate states. |
| Record radio transitions | `await device.connectionTransitions()` | Current phase first, then each published phase. |
| Record every successful RSSI reading | `await device.rssiReadings()` | Future readings with their originating session, including repeats. |
| Observe manager events | `await central.events()` | Future events. Subscribe before `start()` for launch events. |
| Get a fresh measurement | `try await connection.readRSSI()` | The command's own result or error. |

Each event subscription has its own buffer, 64 items by default. A slow reader drains the accepted items before `HistoryError.overflow`. Radio phases describe connection history. Use `case .connected(let connection)` from the current connection state to obtain a usable session.

## Scan with or without a connection

One central runs one scan at a time. Wait for `.poweredOn` before starting one.

- **Record broadcasts.** `try await central.scanForAdvertisements(allowDuplicates: true)` returns an `AdvertisementScan`. Each report contains the peripheral, recognized advertisement fields and that callback's RSSI in dBm, or `nil` if unavailable. This scan clears `peripheralsScanned` and leaves it empty. Keep any device handles you intend to use. The OS controls duplicate delivery. A full buffer ends this scan with `HistoryError.overflow` after buffered reports. Loss in the delegate queue throws `.advertisementOverflow`. Power loss throws `CentralManagerError.notPoweredOn`.
- **Build a device picker.** `try await central.scanForPeripheralsStream(withServices: nil)` keeps the newest 64 pending handles. For the unique list in first-discovery order, read `central.peripheralsScanned.tracked`. Starting a new scan clears this list.
- **Pass native scan options.** Use `scanForPeripherals(withServices:options:)` and `stopScan()` for manual control. Observe discoveries with `events()`. A missing signal strength is `nil` here and in an advertisement report. The optional native delegate still receives the original RSSI.

Keep one consumer per scan. When leaving an advertisement loop early, call `await scan.stop()` if you retain it. A late stop on that handle leaves a replacement scan alone. Reports already buffered can still drain. Cancelling a waiting iterator or releasing the scan and its iterators requests cleanup. The manager-wide `stopScan()` stops whichever scan is active.

### Show the latest report in SwiftUI

Use the peripheral identifier as the row key. Keep the latest `Advertisement` per key if you need the broadcast name and signal. The operating system's device name can differ. `device.rssi` belongs to connected reads.

```swift
import AsyncCoreBluetooth
import SwiftUI

struct DeviceRow: View {
  let report: Advertisement

  private var advertisedName: String? {
    for field in report.advertisementData {
      if case .localName(_, let name) = field { return name }
    }
    return nil
  }

  var body: some View {
    let device = report.peripheral
    let name = advertisedName ?? device.name.tracked ?? device.identifier.uuidString
    HStack {
      Text(name)
      Spacer()
      if let signal = report.rssi { Text("\(signal) dBm") }
      switch device.connectionState.tracked {
      case .connecting: Text("Connecting")
      case .restoring: Text("Restoring")
      case .connected: Text("Connected")
      case .disconnecting: Text("Disconnecting")
      case .disconnected(nil): Text("Offline")
      case .disconnected, .failedToConnect: Text("Retry")
      case .unavailable: Text("Unavailable")
      }
    }
  }
}
```

`.connecting` also covers a system reconnect. To label it “Reconnecting”, remember whether this request previously reached `.connected`. `.restoring` means Core Bluetooth restored a link at launch and the central is still getting ready. Wait for `.connected(let connection)` before using it. A first snapshot of `.disconnected(nil)` cannot tell you whether the user ever tried. Keep that distinction in the app.

## Connect and reconnect

`try await central.connect(device)` waits for a usable `Peripheral.Connection`. Use `try await central.requestConnection(to: device)` when you only need the request accepted. Cancelling one wait leaves other callers and the underlying request alone.

Omit options to join an existing attempt with its current settings. Explicit `ConnectionOptions` require matching, known flags. A positive `startDelay` only makes sense on a new attempt. `autoReconnect` asks the system to reconnect after an established link drops.

A connection belongs to one session. A disconnect can interrupt any command. After reconnecting, rediscover services and characteristics with the new connection. Commands are never replayed.

The `notifications(for:in:)` loop follows a **system reconnect**. Delivery resumes when the loop rediscovers the characteristic and restores its subscription. A clean requested disconnect ends the loop. An unexpected final drop throws the reported error or `PeripheralConnectionError.disconnectedWhileWorking` if Core Bluetooth provides no reason. Powering off Bluetooth ends the session even with `autoReconnect`. Wait for `.poweredOn`, retrieve or rediscover the peripheral, connect again and start a new loop. A later manual connection also needs a new loop. Use device sequence numbers to detect missed measurements during an outage.

**Which session delivered this packet?** The managed loop yields `Data`. A packet buffered on the previous connection can arrive after `device.connectionState.current` shows the new one. If you need the originating session, discover the characteristic on a single `connection` and register `let packets = characteristic.packets()` before enabling notifications. In that loop, use `try await save(packet, connection.session)` even while draining buffered packets. After a reconnect, repeat discovery and registration on the new connection.

## Notifications and command replies

For continuous measurements, the first pull from `device.notifications(for:in:)` registers a reader. Multiple readers share one subscription for a unique service and characteristic. Each has its own buffer, 64 packets by default. Repeated packets count. A slow reader drains its accepted packets before `Characteristic.PacketError.overflow`.

The last reader requests a disable only when the library enabled the switch on this link. A switch already on at discovery stays on when a passive reader leaves. Manual control of a switch enabled by the loop throws `.managedByReader`. For a manual subscription, observe updates with `packets()`.

For duplicate UUIDs or a command that depends on a reply, discover the exact instances, register the packet reader and await confirmation **before** writing.

```swift
let replies = characteristic.packets()
try await connection.setNotifyValue(true, for: characteristic)
try await connection.writeValueWithResponse(command, for: control)
```

Match a response in `replies` to the command using the device protocol. The manual owner also disables the switch when finished. `packets()` registers immediately and includes successful reads. Core Bluetooth shares one callback for reads and notifications, so a read on a notifying characteristic throws `.readWhileNotifying`. In the other direction, starting managed notifications while a read is outstanding can fail with `.readInProgress`. Wait for the read to finish before subscribing. Cancelling the caller can leave the device’s reply outstanding. A new subscription can still fail with `.readInProgress` until that reply arrives or the session ends.

After its first attachment, a managed subscription keeps its place while it rediscovers a unique replacement after a service change or system reconnect. During recovery, a competing read throws `.notificationChangeInProgress` and a manual switch request throws `.managedByReader`. Once notifications are on, reads throw `.readWhileNotifying`. A switch already on at discovery stays under manual control.

Rediscovery is bounded. If the service or characteristic is missing, the loop ends with the discovery error. If the service changes again during setup, the loop retries an invalidated setup once. A second invalidation ends it with `.invalidated`. Start a fresh loop when the device is ready.

**Need the current reading after reconnecting?** Some devices only send a notification when the value changes. For a read on every connection, manage the subscription on that connection. Read first, register `packets()`, then enable notifications. Changes during that gap can be missed. If switching from managed delivery, end every reader and confirm notifications are off on the current handle before reading. A subscription that was already on at discovery needs a manual disable.

A manual reader belongs to one characteristic on one link. After the accepted packets drain, a clean local disconnect ends the loop. A dropped link throws its Core Bluetooth error, or `PeripheralConnectionError.disconnectedWhileWorking` when no reason is available. Service invalidation and new readers on expired handles throw `PeripheralOperationError.invalidated`. A system reconnect needs a new handle and a new manual reader. Use `notifications(for:in:)` if you want that recovery handled for you.

A healthy repeat of `setNotifyValue` completes locally. If a disable fails, `characteristic.isNotifying.current` may still be true even though delivery has stopped. To resume, explicitly call `try await connection.setNotifyValue(true, for: characteristic)` again. This submits a fresh request. A submitted change requires an error-free callback in the requested state. An error or cancellation can leave the switch on. [Recovery and errors](MIGRATION.md#notification-confirmation)

## Send writes in order

Use the limit for the write you intend to send. `try await connection.maximumWriteValueLength(for: .withResponse)` returns the maximum payload for an acknowledged write. Pass `.withoutResponse` for a command. These byte counts can differ and already account for protocol overhead. Only split a large message if your device protocol supports it.

Await each write in a single loop when order matters. Concurrent submissions can change order, including across write modes.

- `writeValueWithResponse(_:for:)` waits for a characteristic acknowledgement.
- `writeValueWithoutResponse(_:for:)` waits for capacity and returns after local submission. Up to 256 writes can wait per peripheral. Slow the producer on `.writeQueueFull`.

Cancellation before handoff skips a queued write. Once handoff starts, even a thrown error can leave its effect unknown. Use a protocol-level confirmation when the effect matters. Retry only if the device can safely process a repeat.

## Restore an iOS subscription

Once the manager is powered on, use `try await central.connect(device)` to accept an inherited link. Core Bluetooth does not tell us its original options. Joining with explicit options throws `.unknownConnectionOptions` when they cannot be checked. In the [workout example](Examples/HeartRate.swift), pass `options: nil` if you accept that policy. Do not silently assume auto-reconnect. A reader started after relaunch can miss early packets.

On relaunch, reuse your restoration identifier and reserve the known subscription **before** starting the central. [Launch.swift](Examples/Launch.swift) shows the full setup.

```swift
let central = await CentralManager(options: [CBCentralManagerOptionRestoreIdentifierKey: "room.monitor"])
let packets = try await central.restoredNotifications(for: reading, in: service, on: savedDeviceID)
await central.start()
```

Keep the central alive while consuming `packets`. One iterator claims the reserved stream. Early packets wait for verification of the inherited subscription. If iOS restores no matching subscription, iteration can throw `CentralManager.RestorationError.notRestored`. The app decides whether to connect. Recovery never scans or enables a missing subscription.

For a restored scan, register `let events = await central.events()` before startup and use `central.restoredState.current` to inspect the snapshot. The new process can call `await central.stopScan()` even before the first power update. Delivery stops locally and the native stop waits for the radio.

## Native access and examples

For APIs that require native objects, add the separate **AsyncCoreBluetoothInterop** product and import it. Its [access closures and forwarding delegates](Sources/AsyncCoreBluetoothInterop/NativeAccess.swift) run on `BluetoothActor`. Never replace the native delegate, retain a borrowed SDK object or issue competing operations. A competing command can consume another caller's reply.

With Xcode's Swift 6.4 toolchain selected and the dependencies available, run `swift test` for the [native tests](Tests/NativeQueueTests/). Run `Examples/macos.sh` to build the [PulseJournal app](Examples/Workout/) and [temperature CSV logger](Examples/TemperatureLog/). The script prints both paths. Launching a client may prompt for Bluetooth access.

### Opening an L2CAP channel

`let channel = try await connection.openL2CAPChannel(psm)` gives you the peer identifier and PSM. Raw channel access belongs to `AsyncCoreBluetoothInterop` through `withUnsafeCBL2CAPChannel`. A successful open says nothing about delivery of application bytes.

**Never wait for stream I/O on BluetoothActor.** A blocking read or write can stall discovery, notifications and disconnects for every manager. [Input availability](https://developer.apple.com/documentation/foundation/inputstream/hasbytesavailable) and [output space](https://developer.apple.com/documentation/foundation/outputstream/hasspaceavailable) can both require an attempted operation to determine readiness. If you use native streams you own their event scheduling, partial transfers, errors and closure. This package offers no asynchronous byte transport.
