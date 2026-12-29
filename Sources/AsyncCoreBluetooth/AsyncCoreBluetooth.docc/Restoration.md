# Restoring after a relaunch

iOS can end your app in the background and start it again when a connected device sends something. To reserve those first packets, register the known subscription **before** starting the manager. Import `AsyncCoreBluetooth`, `CoreBluetooth` and `Foundation`.

## Overview

```swift
let central = await CentralManager(options: [CBCentralManagerOptionRestoreIdentifierKey: "room.monitor"])
let packets = try await central.restoredNotifications(for: reading, in: service, on: savedDeviceID)
await central.start()

for try await packet in packets {
  try await save(packet)
}
```

- Use the same restore identifier every time your app starts.
- Save `device.identifier` when you first connect. That's your `savedDeviceID`.
- Keep the manager alive while you read.
- One iterator claims `packets`. A second fails with `alreadyConsumed`. Additional `device.notifications(for:in:)` readers can follow later packets.

Early packets wait until discovery verifies the same unique subscription. A full staging buffer fails without delivering unverified data. Once verified, the reader follows system reconnects. Leaving the loop leaves the inherited switch on.

### When there's nothing to restore

An ordinary launch or absent subscription can throw `CentralManager.RestorationError.notRestored` when you iterate. Missing or ambiguous attributes can produce discovery errors. Your app decides whether to scan, connect or enable notifications.

### Take over the connection

After `.poweredOn`, retrieve the device with its saved identifier. Call `connect` without options to accept the connection that iOS kept.

```swift
let connection = try await central.connect(device)
```

iOS doesn't say which options it was made with. If you pass your own, you get `unknownConnectionOptions`. You also can't assume that it will reconnect by itself. If you need that, disconnect and connect again with `autoReconnect`.

A reader you start after the relaunch can miss the first packets. That's why `restoredNotifications` exists.

### Restore a scan

`central.restoredState.current` tells you what iOS kept, including a scan. Register `let events = await central.events()` before `start()` to receive discoveries. To stop a restored scan, call `await central.stopScan()` even before the first power update. Delivery stops locally right away. The native stop waits for radio readiness.
