# Using Core Bluetooth objects directly

Most apps never need this. It's for the parts of Core Bluetooth that this library doesn't cover, and for code you already have that expects a delegate.

## Overview

Add the `AsyncCoreBluetoothInterop` product to your target and import it.

```swift
import AsyncCoreBluetooth
import AsyncCoreBluetoothInterop
import CoreBluetooth

func canSend(to device: Peripheral) async -> Bool {
  await device.withUnsafeCBPeripheral { $0.canSendWriteWithoutResponse }
}
```

Closures and forwarding delegates run on `BluetoothActor`, which every manager shares. Keep them short.

The library is using these objects too, so there are three rules.

- **Don't replace the delegate.** Register an observer with `setForwardingDelegate`. Register before `start()` for startup events. The manager or peripheral retains it until replaced or cleared with `nil`.
- **Keep the borrowed object inside the closure.** Return a `Sendable` value.
- **Don't scan, connect, read or write with it.** Your reply can end up with somebody else who's waiting for theirs.

### Open an L2CAP channel

```swift
let channel = try await connection.openL2CAPChannel(psm)
```

This opens the channel and tells you who's on the other end. It doesn't read or write for you. Get the streams from `withUnsafeCBL2CAPChannel`, in the interop product. You look after scheduling them, partial reads and writes, errors and closing.

**Never wait for stream I/O on `BluetoothActor`.** A read or write that blocks holds up every device in your app. [`hasBytesAvailable`](https://developer.apple.com/documentation/foundation/inputstream/hasbytesavailable) and [`hasSpaceAvailable`](https://developer.apple.com/documentation/foundation/outputstream/hasspaceavailable) can both require an attempted operation to determine readiness.
