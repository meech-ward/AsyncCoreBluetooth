# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## 1.0.0

### Fixed

- Preserve the first characteristic and its notifications when discovering another on the same live service ([#6](https://github.com/meech-ward/AsyncCoreBluetooth/issues/6)).
- Match replies to the live attribute in the current session. Capture notification bytes on receipt. Cancel pending work on invalidation and disconnect. Drain an outstanding reply before issuing a matching command after task cancellation.
- Separate scan cancellation from connection lifetimes. Ignore stale queued connection outcomes. Release queued advertisements when a scan ends.
- Preserve the bytes of sliced `Data` for both write modes. Nordic’s mock can now handle a sliced LED request without trapping.
- Keep synchronous SwiftUI reads and stop refreshing inactive views. The Bluetooth executor uses a private serial queue by default.

### Added

- Query `maximumWriteValueLength(for:)` directly and use the limit for the intended write mode ([#4](https://github.com/meech-ward/AsyncCoreBluetooth/issues/4), [#5](https://github.com/meech-ward/AsyncCoreBluetooth/issues/5)). Oversized writes fail locally.
- Access repeated UUIDs through `discoverServiceInstances` and `discoverCharacteristicInstances`. Check `isValid` on existing handles. Use `setDelegate(_:)` for a peripheral delegate.

### Changed

- [Migrate direct mock clients](MIGRATION.md#update-mock-clients) to Nordic CoreBluetoothMock 1.1.2. Swift Collections accepts 1.x releases from 1.1.6.
- `setNotifyValue` returns the confirmed state, including `false` after disable. UUID dictionaries select the first match. Explicit reads on a notifying characteristic throw `PeripheralOperationError.readWhileNotifying`.
- Scan options now reach Core Bluetooth. 0.3.3 accepted them and ignored them. If you already pass the allow-duplicates option, a foreground scan can now report the same device repeatedly.
- A scan keeps the newest 64 pending results. Writes without response queue until the radio has room. The queue holds 256 pending commands. Check `characteristic.error` for local failures on live attributes.

## [0.3.3] - 2025-06-16

### Added
- Add the `withCBPeripheral` method to `Peripheral` that provides safe access to the underlying `CBMPeripheral` instance. This is useful when you need CoreBluetooth features that aren't yet implemented in this library.

## [0.3.2] - 2025-04-25

### Added
- Add RSSI value to Peripheral `readRSSI()`

## [0.3.1] - 2025-03-10

### Fixed
- Fix package dependency for AsyncObservable

## [0.3.0] - 2025-03-10

### Changed
- Changed the API to use `AsyncObservable` for notifications and values. This changed quite a bit of the `AsyncCoreBluetooth` API but check the README and examples for the new API.

## [0.2.0] - 2025-03-07

### Added
- New documentation in `Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc` ([2fea786](https://github.com/meech-ward/AsyncCoreBluetooth/commit/2fea7860a82112ca6fa8afa2b130239674761c81))

### Changed
- Make sure all characteristic continuations are canceled on peripheral disconnect
- Make sure notifications can't be enabled or disabled if they are already in that state
- Make data for read and notify not optional ([78629a6](https://github.com/meech-ward/AsyncCoreBluetooth/commit/78629a694a84165df5959ff916ea564c86bfdfd4))
- Make sure a new peripheral actor is created for each new peripheral instance

### Fixed
- Remove nonisolated lazy property from Peripheral actor

## [0.1.x]

- Initial releases with core functionality
