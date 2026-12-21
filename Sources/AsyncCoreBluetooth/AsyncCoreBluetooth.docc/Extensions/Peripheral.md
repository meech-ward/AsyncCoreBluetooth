# ``AsyncCoreBluetooth/Peripheral``

A device discovered or retrieved through a central manager.

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

## Overview

Use the manager that discovered or retrieved this peripheral to connect.
Wait for `.connected` before issuing commands. A service or characteristic
handle belongs to one connection. After a disconnect, discover fresh
handles even if the peripheral still has the same identifier.

The peripheral serializes requests that share a callback and an attribute.
Cancellation stops the wait, but an issued command can still take effect.
The delegate buffers up to 4,096 callbacks. If the queue overflows, reconnect
and rediscover your attributes before continuing.

### Discover an instance

Use the singular methods to find the first matching instance. The dictionary
methods return one instance per UUID. If a device has two services of the same
type, use the instance methods to preserve both.

```swift
import AsyncCoreBluetooth
import CoreBluetooth

func batteryLevels(on device: Peripheral) async throws -> [Characteristic] {
  let services = try await device.discoverServiceInstances([CBUUID(string: "180F")])
  var levels: [Characteristic] = []
  for service in services {
    let matches = try await device.discoverCharacteristicInstances(
      [CBUUID(string: "2A19")], for: service
    )
    levels.append(contentsOf: matches)
  }
  return levels
}
```

### Match the write mode

Query ``maximumWriteValueLength(for:)`` with `.withResponse` for
``writeValueWithResponse(_:for:)`` or `.withoutResponse` for
``writeValueWithoutResponse(_:for:)``. Use the returned payload size directly.
It already accounts for protocol overhead and can differ between modes.

## Topics

### Identity and connection

- ``identifier``
- ``name``
- ``connectionState``
- ``rssi``
- ``readRSSI()``

### Discovering services

- ``services``
- ``discoverService(_:)``
- ``discoverServices(_:)``
- ``discoverServiceInstances(_:)``
- ``discoverIncludedServices(_:for:)``

### Reading and writing characteristics

- ``discoverCharacteristic(_:for:)``
- ``discoverCharacteristics(_:for:)``
- ``discoverCharacteristicInstances(_:for:)``
- ``readValue(for:)->Data``
- ``setNotifyValue(_:for:)``
- ``maximumWriteValueLength(for:)``
- ``writeValueWithResponse(_:for:)``
- ``writeValueWithoutResponse(_:for:)``

### Delegate integration

- ``setDelegate(_:)``
- ``delegate``
- ``withCBPeripheral(fn:)``
- ``cbPeripheral``
