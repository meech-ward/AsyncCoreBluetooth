# ``AsyncCoreBluetooth/CentralManager``

A central that discovers devices, manages connections, and delivers Bluetooth events.

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

## Overview

Create a manager for the lifetime of your Bluetooth work. The manager lazily
starts its backend. Wait for `.poweredOn` from ``start()`` before scanning,
connecting, or retrieving known peripherals.

A streaming scan returns the newest 64 pending discoveries. Use
``peripheralsScanned`` for a unique list in discovery order. A new scan clears
the list. The manual scan API leaves the scan running until ``stopScan()`` or
a loss of Bluetooth availability.

### Receive advertisement and restoration data

Supply a delegate to ``init(delegate:queue:options:forceMock:)``. Its discovery
callback includes the advertised data and RSSI for that report. On an established
connection, use ``Peripheral/readRSSI()`` to request another signal reading.

For state restoration, configure a restoration identifier and recreate the manager
with the same identifier when the app relaunches. Capture peripheral identifiers
in the delegate's `willRestoreState` callback. Once the manager is powered on,
retrieve the devices and rediscover the services you need.

## Topics

### Starting and observing

- ``init(delegate:queue:options:forceMock:)``
- ``start()``
- ``bleState``

### Scanning

- ``scanForPeripheralsStream(withServices:options:)-([CBUUID]?,_)``
- ``scanForPeripheralsStream(withServices:options:)-([UUID],_)``
- ``scanForPeripherals(withServices:options:)-([CBUUID]?,_)``
- ``scanForPeripherals(withServices:options:)-([UUID],_)``
- ``stopScan()``
- ``isScanning``
- ``peripheralsScanned``

### Connections

- ``connect(_:options:)``
- ``cancelPeripheralConnection(_:)``
- ``retrieveConnectedPeripherals(withServices:)``
- ``retrievePeripherals(withIdentifiers:)``
- ``retrievePeripheral(withIdentifier:)``

### Delegate integration

- ``delegate``
- ``centralManager``
