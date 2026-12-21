# Read a battery level without a user interface

This Swift 6.4 example is an async function for an Apple app or command-line target. It assumes a test device advertising the standard Battery Service. A production app should select a known device and decide how long to wait for it. Filtering by service alone can match several devices.

```swift
import AsyncCoreBluetooth
import CoreBluetooth

enum BatteryError: Error {
  case unavailable
  case scanEnded
  case connectionEnded
  case malformedReading
}

func readBatteryLevel() async throws -> UInt8 {
  let central = CentralManager()
  let serviceID = CBUUID(string: "180F")
  let levelID = CBUUID(string: "2A19")

  let availability = await central.start()
  let state = await availability.first { @Sendable in $0 != .unknown && $0 != .resetting }
  try Task.checkCancellation()
  guard state == .poweredOn else { throw BatteryError.unavailable }

  let scan = try await central.scanForPeripheralsStream(withServices: [serviceID])
  let selection = await scan.first { @Sendable _ in true }
  await central.stopScan()
  try Task.checkCancellation()
  guard let device = selection else { throw BatteryError.scanEnded }

  let connection = await central.connect(device)
  defer { await central.cancelPeripheralConnection(device) }
  for await state in connection {
    try Task.checkCancellation()
    switch state {
    case .connecting:
      continue
    case .connected:
      let service = try await device.discoverService(serviceID)
      let level = try await device.discoverCharacteristic(levelID, for: service)
      let data = try await device.readValue(for: level)
      guard data.count == 1, let percent = data.first, percent <= 100 else {
        throw BatteryError.malformedReading
      }
      return percent
    case .failedToConnect(let reason):
      throw reason
    case .disconnected(let reason):
      if let reason { throw reason }
      throw BatteryError.connectionEnded
    case .disconnecting:
      throw BatteryError.connectionEnded
    }
  }
  try Task.checkCancellation()
  throw BatteryError.connectionEnded
}
```

The function owns its manager and requests disconnect on every exit after starting a connection attempt. To reuse a manager for a retry, have the session owner follow the states returned by `cancelPeripheralConnection` until `.disconnected` or `.failedToConnect`. A failed attempt can stay in `.failedToConnect` indefinitely. Waiting only for `.disconnected` can leave the caller stuck.
