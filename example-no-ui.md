# Read a battery level without a user interface

The [short example](README.md#read-a-battery-level) scans, connects, reads and requests disconnection. Use the [complete Swift 6 example](Sources/AsyncCoreBluetooth/AsyncCoreBluetooth.docc/AsyncCoreBluetoothSample.md) to distinguish an unavailable radio, a dropped link and an invalid battery reading.

Both use a dedicated manager for one operation. When reusing a manager for retries, [wait for a terminal connection state](MIGRATION.md#check-connection-handling) first.
