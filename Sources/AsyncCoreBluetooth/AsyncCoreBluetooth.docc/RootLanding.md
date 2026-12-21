# Choosing a Bluetooth API

Choose a snapshot, a subscription, or an operation according to what the caller needs.

## Overview

A battery gauge needs the last known reading. A button that requests a reading
needs the result of that specific read.

| Goal | API | What the caller receives |
| --- | --- | --- |
| Show a reading in SwiftUI | `characteristic.value.observable` | The UI's latest optional value on the main actor |
| Inspect the latest reading | `await characteristic.value.current` | An immediate snapshot, possibly nil |
| Follow the last reading and later updates | `await characteristic.value.stream` | A cached value if present, followed by successful updates |
| Request a reading | `try await peripheral.readValue(for: characteristic)` | Bytes from the read or a thrown error |
| Observe connection changes | `await peripheral.connectionState.stream` | Current state followed by transitions |

### Choose a write guarantee

Use ``Peripheral/writeValueWithResponse(_:for:)`` when the caller needs an
acknowledgment. Check the characteristic's `properties` for `.write`.

For `.writeWithoutResponse`, the device supplies no acknowledgment.
The queue holds up to 256 waiting commands per connected peripheral.
``Peripheral/writeValueWithoutResponse(_:for:)`` lets the caller continue after
queueing. Check ``Characteristic/error`` for a rejected command. For either type of
write, check ``Peripheral/maximumWriteValueLength(for:)`` and use the device's
protocol to split larger messages.
