# Handling Bluetooth errors

Respond to failure at the point where your app can decide whether to wait, retry, or rediscover a device.

## Overview

### Distinguish a failed connection from a failed operation

``CentralManager/connect(_:options:)`` reports outcomes through
``PeripheralConnectionState``. Handle `.failedToConnect` and `.disconnected`
as well as `.connected`. Stopping an observation leaves the connection active.
Use ``CentralManager/cancelPeripheralConnection(_:)`` to end a connection you own.

After connecting, discovery, reads, and acknowledged writes throw the original
Bluetooth error when the device reports one. A cached value can predate that
operation. Read the result returned by the operation.

| Failure | Suggested response |
| --- | --- |
| ``CentralManagerError/notPoweredOn`` | Follow the manager's state until Bluetooth is available. |
| ``CentralManagerError/alreadyScanning`` | Use the current scan's device list, or have its owner stop it. |
| ``PeripheralOperationError/notConnected`` | Wait for a connection through the same manager. |
| ``PeripheralOperationError/invalidated`` | Discard the expired handle and rediscover its service. |
| ``PeripheralConnectionError/disconnectedWhileWorking`` | Reconnect and repeat discovery before retrying. |
| ``PeripheralOperationError/readWhileNotifying`` | Use `value.stream` or disable notifications before reading. |
| ``PeripheralOperationError/ambiguousRead`` | An outside subscription change interrupted the read. Reconnect and rediscover before reading again. |
| ``PeripheralOperationError/readInProgress`` | Finish the pending read before changing notification state. |
| ``PeripheralOperationError/notificationChangeInProgress`` | Wait for the notification change to finish. |
| ``PeripheralOperationError/unsupportedProperty`` | Check which operations the characteristic advertises. |
| ``PeripheralOperationError/writeTooLong(maximum:)`` | Check the payload limit for your write mode. Split only where the device protocol allows. |
| ``PeripheralOperationError/writeQueueFull`` | Slow the producer. Use acknowledged writes if the protocol requires confirmation. |
| ``PeripheralOperationError/callbackOverflow`` | The link may still show `.connected`. Request disconnection, wait for `.disconnected` or `.failedToConnect`, then reconnect and rediscover. |

### Try a connection again

Wait for `.disconnected` or `.failedToConnect` before calling
``CentralManager/connect(_:options:)`` again. A failed attempt can stay in
`.failedToConnect` indefinitely. Waiting only for `.disconnected` can stall the retry.

The first terminal result wins. The manager ignores outcomes it captured
before a retry started. Core Bluetooth supplies no attempt identifier for
an old callback first delivered after the retry begins. Explicit cancellation
takes precedence over a simultaneous automatic reconnect. A delegate still
receives the framework's original flags.

### Preserve cancellation

Core Bluetooth uses one callback for both reads and notifications on a
characteristic. The library rejects an ambiguous read. If either a cached
sample or a new read is acceptable to the caller, make that choice explicit.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import Foundation

nonisolated func sample(on device: Peripheral, from characteristic: Characteristic) async throws -> Data? {
  do {
    return try await device.readValue(for: characteristic)
  } catch PeripheralOperationError.readWhileNotifying {
    try Task.checkCancellation()
    return await characteristic.value.current
  }
}
```

This function propagates other errors, including cancellation. Cancelling a
waiting task releases that caller. A request already sent to the device can still
take effect. The library consumes its reply before sending a queued request
that would use the same callback. Avoid automatically retrying a write that
might already have been applied. Set an application deadline. If the device
stops replying, disconnect to fail the outstanding operations.
