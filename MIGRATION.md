# Moving from 0.3.3 or 1.x to 2.0

The largest change is where commands live. Keep the `Peripheral` for as long as the app knows the device. Use the `Peripheral.Connection` returned by `connect` for work that belongs to this session. A notification recorder can stay with the device across system reconnects.

**Check dependencies before updating.** The 0.3.3 tag follows the `main` branches of AsyncObservable and IOS-CoreBluetooth-Mock. The tag alone cannot lock those APIs. Preserve a working app's `Package.resolved` and the revisions it records. Do not update the old Bluetooth package's AsyncObservable branch to the new API. For an app staying on 0.3.3, verify a clean build from the known working revisions before making any other dependency changes.

## If you already moved to 1.0

The connection and state examples below apply to the 1.0 maintenance line too. You can skip the 0.3.3 branch workaround. Update any direct AsyncObservable dependency to 2.x at the same time. Remove direct mock dependencies if nothing else needs them. Check the following changes first.

| 1.0 | 2.0 |
| --- | --- |
| `await peripheral.maximumWriteValueLength(for: mode)` | `try await connection.maximumWriteValueLength(for: mode)` checks that the session is current. |
| `await peripheral.writeValueWithoutResponse(data, for: field)` queues a command. | `try await connection.writeValueWithoutResponse(data, for: field)` waits for local submission. The device still sends no acknowledgement. |
| `setNotifyValue` returns the confirmed Boolean. A successful disable returns `false`. | Await the throwing Void method. Observe `field.isNotifying.current` for the current setting. |
| `discoverServiceInstances` and `discoverCharacteristicInstances` return ordered arrays. | `discoverServices` and `discoverCharacteristics` return those arrays on the connection. Keep the singular methods for the first match. |
| `discoverIncludedServices(_:for:)` did nothing. | Decide whether to request actual discovery and handle errors. Remove calls that only invoked the placeholder. |

SwiftPM resolves one version per package identity. Migrate app code that imports AsyncObservable directly before switching Bluetooth. If you need to stage the work, first move preference access and state consumers behind app-owned functions while still on 1.x. Then update both requirements together. A target that only imports AsyncCoreBluetooth needs no helper imports.

A manual reader belongs to one characteristic on one link. After the accepted packets drain, a clean local disconnect ends the loop. A dropped link throws its Core Bluetooth error, or `PeripheralConnectionError.disconnectedWhileWorking` when no reason is available. Service invalidation and new readers on expired handles throw `PeripheralOperationError.invalidated`. A system reconnect needs a new handle and a new manual reader. Use `notifications(for:in:)` for automatic recovery during a system reconnect. Both readers report an unexpected final drop even when the system gives no reason.

Both lines keep the original handle when you discover another characteristic on its live service. Rediscover attributes after a disconnect.

## Upgrade the package graph together

The 0.3.3 manifest uses Swift tools 6.0, iOS 17, macOS 14, watchOS 10, tvOS 17 and visionOS 2. The [2.0 package](Package.swift) requires Swift tools 6.4, iOS 18, macOS 15, watchOS 11, tvOS 18 and visionOS 2. It uses current Swift concurrency settings. Bluetooth builds with the plain products. The helper package offers optional authoring macros.

The 2.0.0 graph uses version requirements for AsyncObservable 2.x and Swift Collections from 1.1.4. It removes CoreBluetoothMock. The 1.x simulator automatically used the mock. In 2.x the simulator builds the native code without providing that simulated radio. Use app-owned sample values for previews and screen tests. Test the Bluetooth link on a physical device.

Upgrade direct uses of the old AsyncObservable API in the same dependency graph, or remove those imports if you only consume Bluetooth state. The product name stays `AsyncCoreBluetooth`. [Installation](README.md#package-and-host-app)

## Lookup requires a ready manager

Call `start()` when the app is ready for Bluetooth. Wait for `.poweredOn`. Use `try await central.retrievePeripheral(withIdentifier: id)`. A successful lookup can return `nil`. A lookup before startup or while unavailable throws `CentralManagerError.notPoweredOn`. Keep the saved identifier on that error. The array variants have the same readiness check. Scanning or looking up a device before startup leaves restoration registration open.

## Handle errors at the call that failed

A failed connection callback forwards the underlying `CBError`. The connection state and manager event still expose `.failedToConnect` with that error. Remove checks for the unused `PeripheralConnectionError.failedToConnect` error. For a missing characteristic, handle `CharacteristicError.unableToFindCharacteristics`. Remove references to `unableToFindCharacteristicService`. A native discovery failure can still carry its own error. Task cancellation uses `CancellationError`.

## Move commands onto a connection

In 0.3.3, calling `await central.connect(device)` started a request and returned a state stream. Callers had to wait for `.connected` before issuing commands on the peripheral. The replacement for a one-shot read is the ordinary success path.

```swift
import AsyncCoreBluetooth
import Foundation

func readBattery(on device: Peripheral, using central: CentralManager) async throws -> Data {
  let connection = try await central.connect(device)
  let service = try await connection.discoverService(BluetoothUUID(assignedNumber: 0x180F))
  let level = try await connection.discoverCharacteristic(BluetoothUUID(assignedNumber: 0x2A19), for: service)
  return try await connection.readValue(for: level)
}
```

The caller retains the powered-on central and supplies a device discovered or retrieved through that same central. The caller also decides when to disconnect.

| Old use | Current call or decision |
| --- | --- |
| Start a connection without waiting for it | `try await central.requestConnection(to: device)`. Success means the request was accepted. |
| Pass a connection options dictionary | Use `ConnectionOptions`, for example `.init(autoReconnect: true)`. Omitted options accept the existing settings. Explicit options must match a known request. |
| Iterate the stream returned by `connect` | Observe `device.connectionState.latestValues` for a usable connection. For a history of radio phases, register `await device.connectionTransitions()` **before** starting the attempt. |
| Switch on `.connected` | Bind `.connected(let connection)`. Handle `.restoring` by waiting for readiness. For `.unavailable`, disconnect before retrying, or retrieve a released device again. |
| Cancel with `cancelPeripheralConnection(_:)` | `try await central.requestDisconnection(from: device)` requests cancellation for everyone. Observe the terminal state separately. Cancelling one waiting task only ends its wait. |
| Reuse a characteristic after reconnect | Rediscover with the replacement connection. Use `connection.isCurrent` to reject stale results. A later command can still fail. |

An initial failure or disconnect may carry a Core Bluetooth error. Handle rejected requests such as `CentralManager.RequestError.conflictingConnectionOptions` at the call site. A rejected join leaves the existing connection alone.

## Migrate observation by intent

| 0.3.3 | 2.0 |
| --- | --- |
| `CentralManager(delegate:queue:options:forceMock:)` | `await CentralManager(options: ...)` from outside `BluetoothActor`. The library owns the serial queue. Replace mock-specific test setup at the app boundary. |
| `for await state in await central.start()` | `for await state in (await central.start()).latestValues` |
| `await device.name.current` | `device.name.current` from any actor |
| `device.name.observable` | `device.name.tracked` on MainActor in a view or Observation scope |
| `device.name.stream` | `device.name.latestValues` for the latest state, including a possible `nil` |
| `characteristic.value.stream` | `characteristic.value.latestValues` for cached `Data?`, or `characteristic.packets()` for future successful reads and notifications |
| `device.rssi.stream` | `device.rssi.latestValues` for cached `Int?`, or `await device.rssiReadings()` for every future successful reading with its session |

A latest-value reader can skip intermediate changes. If your old unwrapped loop saved each sample, use the event API and handle overflow. Dropping `nil` from a state sequence cannot recover skipped samples. A read of `.current` never sends a command.

## Update discovery, reads and writes

- Use `BluetoothUUID(assignedNumber: 0x180D)`, `BluetoothUUID(existingCBUUID)` or the failable `BluetoothUUID(string:)` for Bluetooth types. The saved peripheral identifier remains a Foundation `UUID`.
- Check your scan options. The 0.3.3 wrapper accepted the options dictionary and ignored it. Both 1.x and 2.x pass it to Core Bluetooth. Requesting duplicates can now produce many more discoveries.
- Keep `scanForPeripheralsStream` for recent device handles. Its buffer keeps the newest 64. Use [advertisement scans](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Scanning.md#record-broadcasts) for individual payloads and visible overflow. A recorder leaves `peripheralsScanned` empty. Both the report and manager event use `nil` for unavailable signal strength. Call `await scan.stop()` to end only that advertisement scan.
- Plural discovery returns arrays in order. Replace dictionary subscripts with a singular lookup when the first match is sufficient. Keep separate instances for repeated UUIDs. `discoverIncludedServices(_:for:)` now performs a real asynchronous, throwing operation.
- `Descriptor` is a handle valid for one session. Discover descriptors on the connection, read a `DescriptorValue` and call `writeValue(_:for:)` to write descriptor bytes. Use the notification setter for client configuration.
- `try await connection.readValue(for: characteristic)` throws `.readWhileNotifying` while the switch is on. Use a packet reader or disable the switch and await its confirmation before reading.
- Both write modes now use `try await`. Check `try await connection.maximumWriteValueLength(for: .withoutResponse)` before framing a long message. [Write completion and cancellation](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/Writing.md#know-if-it-worked) have different implications for an application-level retry.

## Notification confirmation

For a continuous subscription to a unique service and characteristic, move the manual discovery and switch code into a single [notification loop](README.md#read-a-heart-rate-monitor). With a manual subscription, register `let replies = characteristic.packets()` first, then call `try await connection.setNotifyValue(true, for: characteristic)`.

The 0.3.3 setter returned `true` for a local match, including an already-disabled switch. When it sent a request it returned the observed Boolean, which could be `false` on a successful disable. Remove Boolean checks for both enable and disable. The new setter returns `Void` and throws on failure.

- A submitted request with a native error throws that error. An error-free callback reporting the opposite state throws `Peripheral.NotificationError.enableRejected` or `.disableRejected`. Even a caller that ignored the old return value must account for this failure path.
- A failed disable can leave the observed value on while packets stop. Read `isNotifying.current` for the latest observation. If you want delivery again, explicitly request `true` and await fresh confirmation. A failed change can surface to a new passive reader until recovery.
- Cancelling an issued change frees the waiter. A conflicting request may throw `.notificationChangeInProgress` until the callback arrives or the session ends. Ensure a failed disable cannot skip any mandatory disconnect in your cleanup.

## Move native access behind the optional product

Add `AsyncCoreBluetoothInterop` to the target only if it needs native SDK access. Use `withUnsafeCBPeripheral` in place of `cbPeripheral` or `withCBPeripheral(fn:)`. Use `withUnsafeCBCharacteristic` in place of `characteristic.characteristic`. Replace direct delegate assignment with `setForwardingDelegate(_:)` on the manager or peripheral. These observers use Apple delegate protocols and run on `BluetoothActor`. The [access closures](Sources/AsyncCoreBluetoothInterop/NativeAccess.swift) let you inspect borrowed SDK objects synchronously. Return a Sendable result and keep live SDK objects inside the closure.
