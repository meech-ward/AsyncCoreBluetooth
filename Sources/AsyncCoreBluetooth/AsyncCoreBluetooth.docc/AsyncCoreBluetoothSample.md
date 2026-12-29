# Reading a battery level

Scan for a compatible device, connect, read its Battery Level characteristic, and release the connection.

## Overview

This example assumes the device advertises the Battery Service (`180F`) and
supports a read of Battery Level (`2A19`). The characteristic contains a single
percentage byte. A device with a different protocol needs a different decoder.

Use a dedicated manager for this operation. The function owns the scan and
connection, so it can stop both when the task ends.

```swift
import AsyncCoreBluetooth
import AsyncObservable
import CoreBluetooth
import CoreBluetoothMock

enum BatteryError: Error {
  case unavailable
  case disconnected
  case invalidReading
}

func batteryPercentage() async throws -> UInt8 {
  let central = CentralManager()
  for await state in await central.start() {
    try Task.checkCancellation()
    if state == .unauthorized || state == .unsupported { throw BatteryError.unavailable }
    guard state == .poweredOn else { continue }

    let serviceID = CBUUID(string: "180F")
    let scan = try await central.scanForPeripheralsStream(withServices: [serviceID])
    let match = await scan.first(where: { @Sendable _ in true })
    await central.stopScan()
    try Task.checkCancellation()
    guard let device = match else { throw BatteryError.unavailable }

    do {
      let value = try await readBattery(on: device, using: central, serviceID: serviceID)
      await central.cancelPeripheralConnection(device)
      return value
    } catch {
      await central.cancelPeripheralConnection(device)
      throw error
    }
  }
  try Task.checkCancellation()
  throw BatteryError.unavailable
}

private func readBattery(
  on device: Peripheral,
  using central: CentralManager,
  serviceID: CBUUID
) async throws -> UInt8 {
  for await state in await central.connect(device) {
    try Task.checkCancellation()
    switch state {
    case .connecting:
      continue
    case .connected:
      let service = try await device.discoverService(serviceID)
      let level = try await device.discoverCharacteristic(CBUUID(string: "2A19"), for: service)
      let data = try await device.readValue(for: level)
      guard data.count == 1, let percentage = data.first, percentage <= 100 else {
        throw BatteryError.invalidReading
      }
      return percentage
    case .failedToConnect(let error):
      throw error
    case .disconnected(let error):
      if let error { throw error }
      throw BatteryError.disconnected
    case .disconnecting:
      throw BatteryError.disconnected
    }
  }
  try Task.checkCancellation()
  throw BatteryError.disconnected
}
```

Cancel the calling task to stop waiting if no device appears. A call to
``CentralManager/cancelPeripheralConnection(_:)`` requests disconnection.
If your workflow needs to wait for completion, iterate its returned states until
the device disconnects or reports a failure.
