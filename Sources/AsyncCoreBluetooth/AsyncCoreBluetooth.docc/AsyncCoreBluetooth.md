# ``AsyncCoreBluetooth``

Find Bluetooth Low Energy peripherals, connect to them, and exchange data using Swift concurrency.

@Metadata {
    @PageImage(purpose: icon, source: "icon", alt: "AsyncCoreBluetooth")
    @PageColor(green)
}

## Overview

A ``CentralManager`` owns a scan and the connections your app opens. Each
``Peripheral`` discovers services, reads values, and writes commands for one device.
Keep the manager alive while you use its peripherals.

Start with <doc:GettingStarted> to find a device. For a complete scan, connection,
and read with cleanup, see <doc:AsyncCoreBluetoothSample>.

## Topics

### Guides

- <doc:GettingStarted>
- <doc:RootLanding>
- <doc:AsyncCoreBluetoothSample>
- <doc:AsyncObservable>
- <doc:SwiftUIIntegration>
- <doc:ErrorHandling>
- <doc:AccessorySetupKit>

### Central and peripheral

- ``CentralManager``
- ``Peripheral``
- ``PeripheralConnectionState``

### Services and attributes

- ``Service``
- ``Characteristic``
- ``Descriptor``

### Errors

- ``CentralManagerError``
- ``PeripheralConnectionError``
- ``PeripheralOperationError``
- ``ServiceError``
- ``CharacteristicError``
- ``AsyncCoreBluetoothError``

### Compatibility types

- ``AdvertisementDataValue``
- ``PeripheralBLEState``

### Tutorial

- <doc:/tutorials/AsyncCoreBluetooth>
