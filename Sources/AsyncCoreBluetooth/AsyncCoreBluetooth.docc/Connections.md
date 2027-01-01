# Connections

`connect` waits for a usable connection. Use the returned connection to discover services, read values and send commands.

## Overview

```swift
let connection = try await central.connect(device, options: .init(autoReconnect: true))
```

**A pending request has [no built-in timeout](https://developer.apple.com/documentation/CoreBluetooth/CBCentralManager/connect%28_%3Aoptions%3A%29).** It can fail, or it can stay pending while a device is out of range. Cancelling one waiter leaves the shared attempt running. To end the attempt or connection for everyone, have its owner call the following method.

```swift
try await central.requestDisconnection(from: device)
```

A successful return means the manager accepted the request. Observe the device’s state to know when the disconnect completes.

To start connecting without waiting for a link, call `requestConnection(to:)`. It returns once the request is accepted, and your view can show the rest from `device.connectionState.tracked`.

### Share a connection between screens

When several windows use one device, keep their `CentralManager` above the windows. Each screen can cancel its own tasks when it closes. Let the shared owner decide when to disconnect.

If something else is already connecting to the device, `connect` joins that attempt. Leave the options out to accept the ones in use. If you pass options, they have to match, or you get `conflictingConnectionOptions`. You get `unknownConnectionOptions` if the manager cannot verify the original flags. A positive `startDelay` only works on a new attempt.

[Nearby](https://github.com/meech-ward/AsyncCoreBluetoothExample/blob/release/2.x/Sources/NearbyScreens/ApplicationSession.swift) shares one connection between several windows.

### Reconnect

`autoReconnect` asks the system to reconnect after an established link drops. When Core Bluetooth reports a retry in progress, `connectionState` goes directly to `.connecting`. A `connect` call already waiting for that attempt keeps waiting.

Keep listening for a new connection. If you stop when the attempt ends, handle both `.failedToConnect(error)` and `.disconnected(reason)`. Register `await device.connectionTransitions()` in advance if you also want the interruption and its reason before each retry.

A managed `notifications` loop follows a system reconnect. For other setup steps, watch for a new connection. Here `configure` performs work that’s safe to repeat.

```swift
for await state in device.connectionState.latestValues {
  guard case .connected(let connection) = state else { continue }
  try await configure(connection)
}
```

Rediscover services and characteristics on each new connection. Old handles can throw `invalidated`. The library never replays commands. Check whether a command took effect before deciding to send it again. If `configure` throws, this example exits the loop and leaves recovery to the caller.

`autoReconnect` doesn't cover everything.

- **Bluetooth was turned off.** That ends the connection. Wait for `.poweredOn`, get the device again and connect.
- **You asked to disconnect.** It stays disconnected.
- **The first attempt failed.** The system only reconnects a device that was connected.

### Find a device you've used before

Save `device.identifier` and you can skip the scan next time. It only works on the same phone or Mac. Wait for `.poweredOn` first.

```swift
guard let device = try await central.retrievePeripheral(withIdentifier: savedID) else {
  return // Scan for it instead.
}
let connection = try await central.connect(device)
```

Two `Peripheral` values compare equal when their identifiers match. A handle from another manager or from before a Bluetooth reset can still fail with `unknownDevice`. Retrieve or rediscover it using the current manager.

### Show the state

Read `device.connectionState.tracked` in a view.

| State | What it means |
| --- | --- |
| `.disconnected(nil)` | Not connected. It's also the state before anyone has tried. |
| `.disconnected(error)` | The connection dropped, and this is why. |
| `.failedToConnect(error)` | The attempt failed. |
| `.connecting` | Connecting, or the system is reconnecting. If you know it was connected before, say “Reconnecting”. |
| `.connected(connection)` | Ready. |
| `.disconnecting` | Someone asked it to disconnect, and it hasn't finished. |
| `.restoring` | iOS kept the connection while your app was gone. Wait for `.connected`. |
| `.unavailable` | The radio reported a connection but there’s no usable session. Disconnect before retrying. If you released the device, retrieve it again. |

`latestValues` can skip brief states. For a record of published phases, register `await device.connectionTransitions()` before requesting the connection. Its first value is the current phase and counts toward the default capacity of 64. A slow reader receives its buffered phases before `HistoryError.overflow`. A phase describes what happened. Use `.connected(let connection)` from `connectionState` for a session that accepts commands.

### Read the signal strength

```swift
let strength = try await connection.readRSSI()
```

The result is in dBm. `device.rssi.tracked` shows the most recent reading in a view. Disconnecting clears it. Register `await device.rssiReadings()` before requesting readings to record future successes with their originating session, including repeats. You still need to request each measurement.
