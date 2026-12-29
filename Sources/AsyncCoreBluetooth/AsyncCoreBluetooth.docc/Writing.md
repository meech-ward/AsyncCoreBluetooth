# Writing

There are two kinds of write. Check the characteristic’s `properties` to see which it supports.

## Overview

- `writeValueWithResponse` waits for the characteristic’s acknowledgement. The device may still have work to do.
- `writeValueWithoutResponse` waits for local capacity and returns once Core Bluetooth accepts the bytes for transmission. The device sends no acknowledgement.

### Check the size

Ask for the limit of the write you're about to send. The two limits can be different. Both already leave room for the protocol's own bytes.

```swift
let limit = try await connection.maximumWriteValueLength(for: .withoutResponse)
```

A longer value throws `writeTooLong`. Only split a message if your device's protocol says how.

### Send in order

Wait for each write in one loop. Two tasks that write at the same time can swap places.

```swift
for chunk in chunks {
  try await connection.writeValueWithoutResponse(chunk, for: characteristic)
}
```

Up to 256 writes **without response** can wait per device. If you get `writeQueueFull`, slow the producer. Awaiting each write in a single task also preserves order when you mix the two modes.

### Know if it worked

If cancellation wins before the library hands a queued write to Core Bluetooth, the library skips it. Once handoff starts, even a cancellation or disconnect error can leave you unsure whether the device acted.

For example, a lock can acknowledge an “unlock” command while the latch is still jammed. To learn whether the latch moved, wait for the device’s status message. Register `packets()` and confirm notifications before sending the command, as shown in the Notifications guide. Retry only when the device can safely process a repeat.
