# Scanning

Wait for `.poweredOn` before you scan. A manager runs one scan at a time, and starting a second one throws `alreadyScanning`.

## Overview

### Find the first matching device

For a test bench with one monitor, scan for its service. This example stops its own scan when it returns. The wait can last indefinitely, so keep the task cancellable.

```swift
import AsyncCoreBluetooth
import CoreBluetooth

@BluetoothActor
func firstDevice(advertising service: BluetoothUUID, using central: CentralManager) async throws -> Peripheral? {
  for await state in central.start().latestValues {
    try Task.checkCancellation()
    if state == .unknown || state == .resetting { continue }
    guard state == .poweredOn else { throw CentralManagerError.notPoweredOn }

    let scan = try central.scanForAdvertisements(withServices: [service])
    defer { scan.stop() }
    for try await report in scan {
      try Task.checkCancellation()
      return report.peripheral
    }
    break
  }
  try Task.checkCancellation()
  return nil
}
```

For a heart rate monitor, pass `BluetoothUUID(assignedNumber: 0x180D)`. When several devices can match, let the user choose.

### Let people choose a device

```swift
import AsyncCoreBluetooth
import CoreBluetooth
import SwiftUI

struct DevicePicker: View {
  let central: CentralManager
  let choose: (Peripheral) -> Void
  @State private var problem: String?

  var body: some View {
    List(central.peripheralsScanned.tracked, id: \.identifier) { device in
      Button(device.name.tracked ?? "Unnamed") { choose(device) }
    }
    .overlay { if let problem { Text(problem) } }
    .task {
      problem = nil
      do { try await scan() }
      catch is CancellationError { return }
      catch { problem = error.localizedDescription }
    }
  }

  private func scan() async throws {
    for await state in await central.start().latestValues where state == .poweredOn {
      for await _ in try await central.scanForPeripheralsStream(withServices: nil) {}
    }
  }
}
```

SwiftUI cancels the view’s task when it disappears. Cancelling a pending read or releasing the stream and its iterators requests cleanup. The stream keeps the newest 64 pending handles. The list keeps one row per device in first-discovery order, even after stopping. Starting a new scan clears it.

Pass the services you're looking for instead of `nil`, and you'll only see devices that advertise them.

To start and stop with a button, call `scanForPeripherals(withServices:)` and `stopScan()`. They fill the same list.

### Say what's wrong

`.poweredOn` might never come. Bluetooth can be off, or someone can say no to the permission. Tell them what to do about it.

```swift
import AsyncCoreBluetooth
import CoreBluetooth
import SwiftUI

struct FindDevice: View {
  let central: CentralManager
  let choose: (Peripheral) -> Void

  var body: some View {
    switch central.bleState.tracked {
    case .poweredOff: Text("Turn on Bluetooth to find your device.")
    case .unauthorized: Text("Allow Bluetooth for this app in Settings.")
    case .unsupported: Text("This device can't use Bluetooth accessories.")
    default: DevicePicker(central: central, choose: choose)
    }
  }
}
```

The state is `.unknown` until Bluetooth has started, so don't show an error for that one.

### Show the signal strength

`device.rssi` is for a device you're connected to. While you're scanning, the signal strength comes with each advertisement.

```swift
import AsyncCoreBluetooth
import Foundation
import Observation

@MainActor @Observable
final class SignalList {
  private(set) var latest: [UUID: Advertisement] = [:]

  func scan(with central: CentralManager) async throws {
    for try await report in try await central.scanForAdvertisements(allowDuplicates: true) {
      latest[report.peripheral.identifier] = report
    }
  }
}
```

`report.rssi` is in dBm. It's `nil` when Core Bluetooth doesn't know.

`device.name` is the name the system remembers, and it can be out of date. The advertisement may have a newer one.

```swift
extension Advertisement {
  var localName: String? {
    for case .localName(_, let name) in advertisementData { return name }
    return nil
  }
}
```

### Record broadcasts

Some sensors put their readings in the advertisement, so you never have to connect. Use `scanForAdvertisements` for those too.

- **Repeats.** Pass `allowDuplicates: true` to hear from the same device more than once. The system still decides how often.
- **The device list stays empty.** This kind of scan doesn't fill `peripheralsScanned`. Keep the devices you want.
- **Falling behind.** If 64 reports are waiting and another arrives, the scan stops. You get the ones that were waiting, then `HistoryError.overflow`. Pass a bigger `capacity` for a slower reader. `HistoryError.advertisementOverflow` means that reports came in faster than the library could collect them.
- **Leaving early.** Cancelling a waiting iterator or releasing the scan and all its iterators requests cleanup. If you `break` and keep the scan, call `await scan.stop()`. It stops only that scan. Buffered reports can still drain. The manager’s `stopScan()` stops whichever scan is active.
- **One loop for each scan.** If two parts of your app need the reports, read them once and share them.
- **Bluetooth turned off.** The loop throws `CentralManagerError.notPoweredOn`.

### Use Core Bluetooth's own options

`scanForPeripherals(withServices:options:)` takes the same dictionary as Core Bluetooth. It runs until you call `stopScan()` or Bluetooth is turned off.

Register `let events = await central.events()` before starting the scan. Each reader buffers 64 events by default. A slow reader drains its buffer before `HistoryError.overflow`. Stopping a scan discards discoveries still waiting for processing.

If more than 256 advertisements await processing, all active event readers drain their buffers and throw `HistoryError.advertisementOverflow`. An advertisement recording stops. A manual or peripheral stream scan continues.

### Scan in the background on iOS

For ordinary background scans, enable the `bluetooth-central` background mode, pass specific service UUIDs and expect iOS to ignore the duplicates option.

On iOS 26 and later, [Apple documents a Live Activity exception](https://developer.apple.com/documentation/corebluetooth). Call `await central.start()` and start a Live Activity while the app is in the foreground. The system can then allow foreground scanning privileges in the background, including an unfiltered scan and duplicate reports. Neither mode guarantees every broadcast.
