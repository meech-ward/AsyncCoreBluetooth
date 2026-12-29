# Moving from 0.3.3 to 1.0

Keep your calls to scan, connect, discover, read and write. Check these differences before you upgrade.

- **Scan options now take effect.** 0.3.3 accepted the options and ignored them. If you ask for duplicates, a foreground scan can report the same device many times. For a picker, use `peripheralsScanned` to list each device once. Avoid connecting on every advertisement.
- **Reads on a notifying characteristic now throw.** [Choose a stream or a separate read](#check-which-data-you-get).
- **If you use CoreBluetoothMock directly**, [migrate to Nordic’s release](#update-mock-clients) and check that your delegate methods still run.
- **If member import visibility is enabled**, import `AsyncObservable` for state and stream members and `CoreBluetoothMock` for manager states such as `.poweredOn`. The Bluetooth product already brings in both modules.

## Change the requirement

A dependency starting at 0.3.3 stays below 1.0. Upgrade explicitly and keep your previous manifest and lockfile together for rollback.

1. In Xcode or SwiftPM set AsyncCoreBluetooth to `from: "1.0.0"`. If the app imports AsyncObservable or AsyncObservableUserDefaults directly, set its AsyncObservable requirement to `from: "1.0.0"` too. Remove older local overrides or branch requirements.
2. Replace any direct mock fork reference as described below. Swift Collections can use any compatible 1.x release starting at 1.1.6.
3. Resolve the app with Xcode or run `swift package resolve`. Inspect `Package.resolved`. Both libraries should use 1.x tags, the mock should resolve to `https://github.com/nordicsemi/IOS-CoreBluetooth-Mock.git` at 1.1.2, and Collections should use 1.1.6 or a newer 1.x release. Confirm the mock callbacks still run. Save the new working lockfile with your app.
4. If the upgrade cannot proceed, restore your prior manifest and lockfile together. Keep the previous checkouts available. A fresh version-based install of 0.3.3 can fail because that tag depends on branches.

## Update mock clients

The package now uses [Nordic’s 1.1.2 release](https://github.com/nordicsemi/IOS-CoreBluetooth-Mock/tree/1.1.2). It supplies the adapter on real devices too. If your app names the old fork directly, switch every direct requirement to the same Nordic URL and exact 1.1.2 release. Both repositories have the same SwiftPM identity. Update the lockfile and check the resolved URL and revision. A direct branch requirement on the old fork can override the tagged Nordic dependency even when SwiftPM reports success. Keep the original branch on an older build until you are ready to migrate.

- For `CBMCentralManagerDelegateProxy`, replace `didDisconnectPeripheral` with `didDisconnect`. The closure receives manager, peripheral, timestamp, reconnect flag and error. Existing three-argument `didDisconnect` closures also need adapting.
- Use `CBMServiceMock(..., includedServices: [...])`. Supply empty lists explicitly for empty simulated discoveries. Test expected notification and read counts.
- Check every `CBMPeripheralSpecDelegate` method. Use the mock subclasses `CBMCharacteristicMock`, `CBMDescriptorMock` and `CBMServiceMock`. An old method taking `CBMCharacteristic` can still compile and never be called. A read can fall through to the default denial.
- In simulated state restoration, supply a list of `CBMPeripheralSpec` instances for the peripherals key. Use the connected builder with a device in range for a connected fixture. The earlier array of preview objects can silently yield no restored devices. Restoring scan services or options now resumes scanning. Use `await manager.stopScan()` before starting a fresh scan.
- Nordic's simulated near, immediate and far levels center on −70, −40 and −100 dBm. Set `CBMCentralManagerMock.simulateRSSIDeviation(.none)` for deterministic checks. Keep a strong owner for the mock peripheral delegate.
- A mock device can appear in a scan and stay in `.connecting` indefinitely. In addition to `.connectable(...)`, include `CBMAdvertisementDataIsConnectable: true as NSNumber` in the advertisement. Run your app's simulations, including restoration and reconnect, after the switch.

## Which existing calls still work?

- The original `Descriptor` remains a raw `CBMDescriptor`. `await device.discoverIncludedServices(nil, for: service)` still returns Void and does nothing.
- Exhaustive switches over `CentralManagerError` and `ServiceError` continue to work. New local operation errors use `PeripheralOperationError`.
- Keep your existing synchronous SwiftUI reads on the main actor. Elsewhere, acquire `let connection = await device.connectionState` and then use `connection.current` or `connection.stream`. Equality compares identifiers and cannot establish ownership by a specific manager.
- You can replace `withCBPeripheral` for write sizes with [a direct call for your write mode](README.md#choose-the-write-size).

## Check connection handling

Keep the manager alive, wait for `.poweredOn` and retrieve saved identifiers through that same manager. A rejected request can report `.failedToConnect` on the returned stream without changing the device's state. This matters if the device belongs to a different manager or the radio became unavailable between a screen refresh and a tap.

This example watches a single attempt. It exits on success, failure or cancellation. Core Bluetooth sets no deadline for a connection attempt. Cancelling the observer leaves the attempt active. Its owner can call `await central.cancelPeripheralConnection(device)` to stop it.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import CoreBluetooth

enum ConnectionError: Error { case ended }

func waitForConnection(_ device: Peripheral, using central: CentralManager) async throws {
  try Task.checkCancellation()
  for await state in await central.connect(device) {
    try Task.checkCancellation()
    switch state {
    case .connecting: continue
    case .connected: return
    case .failedToConnect(let error): throw error
    case .disconnected(let error):
      if let error { throw error }
      throw ConnectionError.ended
    case .disconnecting: throw ConnectionError.ended
    }
  }
  try Task.checkCancellation()
  throw ConnectionError.ended
}
```

Use the cached handle’s `observable` for the current label in SwiftUI. Wait for `.failedToConnect` or `.disconnected` before retrying. Rediscover services and characteristics after invalidation or reconnect. Cancelling a task waiting on an issued command cannot undo the command.

## Check which data you get

- A UUID can occur more than once. The UUID helpers now choose the first matching instance. Earlier characteristic discovery could overwrite an earlier match with a later one. Use `discoverServiceInstances` and `discoverCharacteristicInstances` for a generic explorer, and keep the specific handles.
- `setNotifyValue` returns the confirmed notification state. A successful disable returns `false`, including when already disabled. An error throws.
- An explicit read while notifying on the same characteristic throws `.readWhileNotifying`. Finish pending reads before changing the subscription. To follow notifications, get `await field.value.stream` before enabling them. A cached reading can replay first. Snapshot reads can skip intermediate values.
- Keep native delegate work short. The default native queue is private. Isolate view updates on the main actor. A snapshot of a collection of devices and a reader of individual advertisements have different loss guarantees. See the [session rules](README.md#session-rules).

## Earlier standalone example

The old `.state` properties and `startStream()` predate 0.3. On the main actor use `central.bleState.observable`, `device.identifier` and `device.name.observable` while rendering. Use `await central.start()` and `try await central.scanForPeripheralsStream(withServices:)` to iterate a scan. The similarly named `scanForPeripherals` starts a scan and returns `Void`. See the [SwiftUI examples](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/SwiftUIIntegration.md).

## Try the 1.x branch

To test the two 1.x branches together without relying on tags, use temporary checkouts.

1. Clone [AsyncCoreBluetooth 1.x](https://github.com/meech-ward/AsyncCoreBluetooth/tree/release/1.x) and [AsyncObservable 1.x](https://github.com/meech-ward/AsyncObservable/tree/release/1.x) into sibling folders named `AsyncCoreBluetooth` and `AsyncObservable`.
2. In the Bluetooth checkout’s `Package.swift`, replace the AsyncObservable dependency with `.package(path: "../AsyncObservable")`, keeping its trailing comma.
3. From the Bluetooth checkout run `swift test -c release -j 2` with Xcode selected. To try the package in an app, add the Bluetooth checkout as a local package after removing any conflicting requirements in your test copy.
