# ``AsyncCoreBluetooth``

Find a nearby Bluetooth device, connect to it, and read, write or subscribe using Swift concurrency.

## Overview

Keep one ``CentralManager`` alive while you use its devices. A ``Peripheral`` represents a device. A ``Peripheral/Connection`` represents one session with it. Discover services and characteristics again on a new session.

## Topics

### Find and connect

- <doc:Scanning>
- <doc:Connections>

### Exchange data

- <doc:Notifications>
- <doc:Writing>

### System integration

- <doc:Restoration>
- <doc:NativeAccess>
