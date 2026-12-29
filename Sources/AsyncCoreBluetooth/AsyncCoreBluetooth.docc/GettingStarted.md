# Getting started with AsyncCoreBluetooth

Start a central manager and find a peripheral advertising the Battery Service.

## Overview

### Add the package

Add the AsyncCoreBluetooth package and link its product to your target. SwiftPM resolves AsyncObservable 1.x from 1.0.0, Nordic CoreBluetoothMock at 1.1.2 and Swift Collections 1.x from 1.1.6.

With member import visibility enabled, import `AsyncObservable` for state and stream members.
Import `CoreBluetoothMock` to check manager states such as `.poweredOn`, even on real devices.
The Bluetooth product brings in both modules.

The package uses Swift 6 and targets iOS 17, macOS 14, watchOS 10, tvOS 17, and visionOS 2 or later.

For an app that uses Bluetooth directly, supply a purpose string for
`NSBluetoothAlwaysUsageDescription` in the app target. A sandboxed macOS app also
needs Bluetooth access in its App Sandbox settings.

### Start the central manager

Create a ``CentralManager`` where your app owns its Bluetooth work.
Calling ``CentralManager/start()`` starts the manager once and returns a state
subscription. The first value can be `.unknown`. Wait for `.poweredOn` before
scanning or retrieving a saved identifier.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import CoreBluetooth
import CoreBluetoothMock

func findBattery(using central: CentralManager) async throws -> Peripheral? {
  for await state in await central.start() {
    try Task.checkCancellation()
    switch state {
    case .poweredOn:
      let service = CBUUID(string: "180F")
      let scan = try await central.scanForPeripheralsStream(withServices: [service])
      let device = await scan.first(where: { @Sendable _ in true })
      await central.stopScan()
      try Task.checkCancellation()
      return device
    case .unauthorized, .unsupported:
      return nil
    default:
      continue
    }
  }
  try Task.checkCancellation()
  return nil
}
```

This example waits through power-off so the user can turn Bluetooth on. Provide a
way to cancel the task if there is no matching device. For a user-selected
peripheral, display ``CentralManager/peripheralsScanned`` and stop scanning when
the user makes a selection.

### Connect and discover attributes

Calling ``CentralManager/connect(_:options:)`` returns a stream of connection states.
Wait for `.connected` before discovery. Handle `.failedToConnect` and `.disconnected`
so a failed attempt doesn't leave the caller waiting for success. An attempt has no
time limit. Call ``CentralManager/cancelPeripheralConnection(_:)`` to give up on one.

A service UUID identifies a type of service. The peripheral's `identifier` is
a Foundation UUID that you can save and pass to
``CentralManager/retrievePeripheral(withIdentifier:)`` on a later launch.
Retrieve the device through the manager you'll use to connect.

See <doc:AsyncCoreBluetoothSample> for a full connection and read, or
<doc:SwiftUIIntegration> for a device list that follows the scan.
