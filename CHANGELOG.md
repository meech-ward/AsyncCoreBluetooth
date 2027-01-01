# Changelog

## 2.0.1 · Swift 6.4

- During a system reconnect, `connectionState` now goes directly to `.connecting`. In 2.0.0 another actor could briefly see `.disconnected` and stop listening. A `connect` call already waiting for the attempt now waits through the retry. Use `connectionTransitions()` for both phases and the disconnect reason.

## 2.0.0 · Swift 6.4

See [migration from 0.3.3 or 1.x](MIGRATION.md) for source and runtime changes.

### Breaking changes

- `connect` waits for a `Peripheral.Connection`. Session-bound commands use that connection. Connection state, connection requests and disconnection requests have separate APIs.
- `packets()` reports link loss or service invalidation. Both `packets()` and `notifications(for:in:)` drain accepted values and report unexpected final disconnects even when Core Bluetooth supplies no error. A clean requested disconnect ends normally.
- The [package](Package.swift) targets Swift 6.4, iOS 18, macOS 15, watchOS 11, tvOS 18 and visionOS 2. It uses Core Bluetooth directly and versioned dependencies. CoreBluetoothMock and the `forceMock` initializer option are gone.
- Read current state with `.current`, participate in Observation with `.tracked` or sample the latest state with `.latestValues`. Use dedicated streams for repeated events.
- Discovery uses `BluetoothUUID` and returns ordered arrays, preserving duplicate instances. Commands validate their handles against the current session.
- `setNotifyValue` returns `Void` and throws if confirmation fails. Reads on a notifying characteristic throw. Writes without response wait for local transmit capacity and can throw.
- Lookups throw while the manager is unavailable. Repeated discovery refreshes the existing device name.
- L2CAP channel opening and metadata remain in the main product. Stream access requires the native interop product.
- Native access and delegate forwarding moved to the optional `AsyncCoreBluetoothInterop` product.

### Fixed

- Keep an established notification loop alive while rediscovering its unique characteristic after a service change or system reconnect. A competing read throws `notificationChangeInProgress` and a manual switch change throws `managedByReader` during recovery.
- Allow immediate disconnect after callback overflow, even when the queued callbacks have yet to drain.

### New capabilities

- Advertisement recorders no longer retain a separate list of every discovered device. Both discovery APIs report unavailable RSSI as `nil`.
- Scan-specific stop, advertisement payloads with signal strength, manager events, ordered radio transitions and session-tagged RSSI readings.
- Shared notification subscriptions across system reconnects, explicit packet readers and a reservation for the first restored notification on an iOS relaunch.
- Included services, descriptor discovery and typed descriptor reads, maximum write lengths and L2CAP channel opening.
- A [SwiftUI workout](Examples/Workout/) and a [CSV temperature recorder](Examples/TemperatureLog/).

### Reliability

- An explicit enable after a failed switch change can restore delivery even if Core Bluetooth still reports notifications enabled.
- An issued command keeps its reply slot after cancellation until a callback or session teardown. Cancellation before write handoff skips the queued operation.
- Stopping a restored scan before the first power update ends local delivery immediately. The native stop waits for radio readiness.

## 1.0.0 · Maintenance

The maintenance release keeps the 0.3.3 connection streams, delegate integration and synchronous UI reads. It fixes sibling discovery and notification routing, exposes per-mode write limits and pins Nordic CoreBluetoothMock 1.1.2. Swift Collections can update within 1.x starting at 1.1.6. Direct mock clients must migrate.

## 0.3.3 · 2025-06-16

Added `Peripheral.withCBPeripheral(fn:)` for closure-based access to the underlying peripheral.

## 0.3.2 · 2025-04-25

Added `Peripheral.readRSSI()`.

## 0.3.1 · 2025-03-10

Corrected the AsyncObservable package dependency.

## 0.3.0 · 2025-03-10

Adopted AsyncObservable for values and notifications.

## 0.2.0 · 2025-03-07

Added package documentation. Updated disconnect cleanup, notification requests, read results and peripheral identity handling.

## 0.1.x

Initial releases.
