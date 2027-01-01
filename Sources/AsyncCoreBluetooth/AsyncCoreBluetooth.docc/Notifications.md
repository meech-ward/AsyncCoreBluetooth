# Notifications

Use a managed loop for a stream of measurements. Control the switch yourself when you need confirmation that notifications are on before you send a command.

## Overview

| | `device.notifications(for:in:)` | `characteristic.packets()` |
| --- | --- | --- |
| Turns notifications on and off | The library, if it enabled the switch | You |
| When the system reconnects | Keeps going | Ends. Discover the characteristic again and start over |
| Good for | Measurements you want for as long as you're listening | A switch in your UI, replies to commands, a device with two services of the same type |

### Let the library manage it

```swift
_ = try await central.connect(device, options: .init(autoReconnect: true))
for try await packet in device.notifications(for: measurement, in: heartRate) {
  try await save(packet)
}
```

- **Connect first.** On a device that isn't connected or connecting, the loop throws `notConnected`.
- **Readers share one subscription.** Each loop has its own buffer of 64 packets by default. When the last reader leaves, the library asks to turn notifications off if it enabled them on this connection. The device stays connected.
- **Repeats count.** The same bytes twice are two packets.
- **Listening starts on the first pull.** Creating the sequence alone doesn’t register a reader.

#### When the loop ends

| What happened | What the loop does |
| --- | --- |
| The connection dropped and the system reconnected | Rediscovers the characteristic and resumes delivery. Packets sent during the gap can be lost. |
| The device changed its services | Tries to find the replacement characteristic. |
| You called `requestDisconnection` | Ends normally. |
| The device dropped for good | Throws the Bluetooth error, or `disconnectedWhileWorking` if there wasn't one. |
| Bluetooth was turned off | Throws. Wait for `.poweredOn`, connect again and start a new loop. |
| Your code fell more than 64 packets behind | Gives you the packets it has, then throws `Characteristic.PacketError.overflow`. |
| You cancelled the task | A pending or subsequent pull throws `CancellationError`, even if a packet is buffered. |

To allow for a slower reader, pass a bigger `capacity`. To notice packets you missed during a dropout, use a sequence number if your device sends one.

A missing service or characteristic ends the loop with the discovery error. If another service change invalidates setup, the loop retries that setup once. A second invalidation throws `invalidated`. Start a new loop when the device is ready. A later manual connection also needs a new loop.

### Manage it yourself

Get the packets before you turn notifications on. Otherwise you can miss the first one.

```swift
let connection = try await central.connect(device)
let service = try await connection.discoverService(heartRate)
let field = try await connection.discoverCharacteristic(measurement, for: service)

let packets = field.packets()
try await connection.setNotifyValue(true, for: field)
for try await packet in packets {
  try await save(packet)
}
```

The owner of a manual switch also turns it off with `setNotifyValue(false, for:)`. Repeating a confirmed setting can finish locally. A change sent to the device needs an error-free callback reporting the requested state. The opposite state throws `enableRejected` or `disableRejected`.

For a switch in your UI, show `field.isNotifying.tracked` and the latest reading from `field.value.tracked`.

`packets()` registers immediately and includes successful reads and repeated packets. It belongs to one characteristic on one connection. After buffered packets drain, a requested clean disconnect ends the loop. A dropped link throws its error or `disconnectedWhileWorking`. A service change that invalidates the characteristic throws `invalidated`. Discover a new handle and register again on the next connection.

#### Send a command and wait for the reply

Listen, wait for confirmation, then send. If you send first, a fast device can answer before you're listening.

```swift
let replies = characteristic.packets()
try await connection.setNotifyValue(true, for: characteristic)
try await connection.writeValueWithResponse(command, for: control)
```

Read from `replies` and match the response to the command using your device’s protocol. A write acknowledgement by itself says nothing about the response payload.

#### Know which connection a packet came from

After a quick reconnect, a packet from the old connection can still be waiting in the buffer. `device.notifications` only gives you the bytes. When you manage it yourself, the characteristic belongs to one connection, so you can use `try await save(packet, connection.session)` even while draining old packets.

#### Get the current value after every reconnect

Some devices only send a notification when the value changes, so after a reconnect you could wait a long time. Read the value first, then get `packets()`, then turn notifications on. A change in the gap can be missed. When switching from managed delivery, end all readers and confirm the switch is off before reading.

### Reads and notifications don't mix

Core Bluetooth delivers both through one callback, so the library refuses anything it couldn't tell apart.

| You tried to | You get | Do this |
| --- | --- | --- |
| Read while notifications are on | `readWhileNotifying` | Use the next packet, or turn notifications off first |
| Turn notifications on during a read | `readInProgress` | Wait for the read to finish. Cancelling isn't enough, because the device still has to answer |
| Read while an established loop recovers its characteristic | `notificationChangeInProgress` | Let the loop recover and use its packets. To read, stop the loop and confirm the switch is off |
| Call `setNotifyValue` while the library owns the switch, including during recovery | `managedByReader` | Stop the loops first |
| Start a loop after you called `setNotifyValue(true)` | `alreadyNotifying` | Use `packets()`, or turn notifications off first |
| Start a loop when the device has two matches | `ambiguousService` or `ambiguousCharacteristic` | Discover the one you want and manage it yourself |

### Two rare cases

**Notifications were already on when you discovered the characteristic.** This can happen when iOS restores a subscription. The loop listens and leaves them on when it stops. You can still turn them off with `setNotifyValue`.

**Turning notifications off failed.** `isNotifying` can still be true while no packets arrive. If a change is still pending, wait for its callback or end the session. Cancellation alone doesn’t free the switch.

- **You control the switch.** Register `packets()` and explicitly call `setNotifyValue(true, for:)` for fresh confirmation. Verify that a new packet arrives.
- **You want a managed loop.** A new reader can receive the earlier failure while the switch still reports on. A manual enable leaves it under manual control, so a managed reader can then get `alreadyNotifying`. After all readers and cleanup have finished, the owner can explicitly request `setNotifyValue(false, for:)` on the same characteristic. Wait for a successful off before starting the managed loop. If you own the connection, reconnecting and discovering a fresh handle is another option. Never take the switch from a running reader.
