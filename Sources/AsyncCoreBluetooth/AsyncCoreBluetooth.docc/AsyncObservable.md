# Observing state and notifications

Read the last known value, follow state changes, or subscribe to a characteristic.

## Overview

### Read a snapshot

Use `current` to inspect the latest value. Use `stream` to start an independent
subscription. From another actor, obtain a read handle once with
`let reading = await characteristic.value`. Accessing `reading.current` and
`reading.stream` is then synchronous.

In a SwiftUI view, read `observable` on the main actor. It uses the same
storage as `current`, even while a refresh is pending. Reading it requests
a future invalidation. SwiftUI can combine several updates in one refresh.
After the last read there can be one final invalidation.

Read a value once into a local constant if several parts of a view must agree.
Two separate reads can straddle a Bluetooth callback. If multiple fields must
change together, store them as one snapshot in the model that owns them.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import Foundation

nonisolated func cachedValue(of characteristic: Characteristic) async -> Data? {
  await characteristic.value.current
}

nonisolated func followConnection(_ device: Peripheral) async {
  for await state in await device.connectionState.stream {
    guard !Task.isCancelled else { return }
    print(state.description)
    switch state {
    case .disconnected, .failedToConnect: return
    case .connecting, .connected, .disconnecting: continue
    }
  }
}
```

A state subscription begins with the current value. This example follows
an active session and returns immediately for an already disconnected device.
To observe a new attempt, iterate the stream returned by
``CentralManager/connect(_:options:)`` so you also receive immediate rejections.

State subscriptions buffer subsequent updates without a size limit.
Cancel unused readers. Streams for
``Characteristic/value`` and ``Peripheral/rssi`` skip nil.
If a read fails, the previous successful value remains cached. Check the thrown
error or observe ``Characteristic/error`` for the failure.

### Receive notifications

Get the stream before enabling notifications. Keep the same handle when
discovering other characteristics on the service. A subscription can replay
a cached value first. Each successful callback then supplies a value, even
if the bytes equal the previous sample.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import Foundation

nonisolated func listen(to field: Characteristic, on device: Peripheral) async throws {
  let readings = await field.value.stream
  guard try await device.setNotifyValue(true, for: field) else { return }
  for await data in readings {
    try Task.checkCancellation()
    print(data)
  }
  try Task.checkCancellation()
}
```

The session owner cancels the reader when the connection ends or the service
is invalidated. Canceling a reader does not change the device's notification
setting. Disable notifications once the last consumer is done.
