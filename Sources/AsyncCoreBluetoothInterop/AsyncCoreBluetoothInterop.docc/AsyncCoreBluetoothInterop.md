# ``AsyncCoreBluetoothInterop``

Inspect live Core Bluetooth objects or forward native callbacks to an existing delegate.

## Overview

Add the `AsyncCoreBluetoothInterop` product alongside `AsyncCoreBluetooth` when your app needs direct access to Apple’s SDK objects. Most apps can scan, connect and exchange packets with the main product alone.

The access closures run synchronously on `BluetoothActor`. Return a `Sendable` result. Keep borrowed objects inside the closure, leave the library’s delegates in place and issue commands through the library. A competing native operation can consume a reply that another caller needs.

Keep forwarding delegates short. Managers and peripherals retain their observers until you replace them or pass `nil`. Blocking stream I/O here can stall every device.

### Inspect a native object

- ``AsyncCoreBluetooth/CentralManager/withUnsafeCBCentralManager(_:)`` starts the manager if necessary.
- ``AsyncCoreBluetooth/Peripheral/withUnsafeCBPeripheral(_:)`` lets you inspect the device.
- ``AsyncCoreBluetooth/Characteristic/withUnsafeCBCharacteristic(_:)`` exposes the characteristic’s live value, which can change between callbacks.
- ``AsyncCoreBluetooth/L2CAPChannel/withUnsafeCBL2CAPChannel(_:)`` gives you the native channel. You own stream scheduling and closure.

### Observe native callbacks

Use ``AsyncCoreBluetooth/CentralManager/setForwardingDelegate(_:)`` before `start()` to capture startup events. Use ``AsyncCoreBluetooth/Peripheral/setForwardingDelegate(_:)`` to observe a device’s callbacks after the library processes them.
