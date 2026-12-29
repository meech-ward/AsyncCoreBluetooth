# Connecting after accessory setup

Use the Bluetooth identifier from an accessory selected through AccessorySetupKit.

## Overview

On supported systems, let your app's AccessorySetupKit session present the
accessory picker. When the session reports an accessory, copy its optional
`bluetoothIdentifier` into a Foundation `UUID?`. Keep the setup session and its
event handling in the app. Pass the identifier to the central manager once
Bluetooth is powered on.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import CoreBluetoothMock
import Foundation

func selectedPeripheral(
  bluetoothIdentifier: UUID?,
  using central: CentralManager
) async throws -> Peripheral? {
  guard let bluetoothIdentifier else { return nil }
  for await state in await central.start() {
    try Task.checkCancellation()
    if state == .unauthorized || state == .unsupported { return nil }
    if state == .poweredOn {
      return await central.retrievePeripheral(withIdentifier: bluetoothIdentifier)
    }
  }
  try Task.checkCancellation()
  return nil
}
```

A nil result can mean the accessory has no Bluetooth identifier, the radio is
unavailable, or the system cannot retrieve that device. Offer a way to revisit
accessory selection. Avoid connecting to another device just because it
advertises the same service.

Use the same manager to call ``CentralManager/connect(_:options:)``.
After it reports `.connected`, discover the attributes for that session.
If the user removes the accessory, cancel the app's connection and discard
its saved identifier.
