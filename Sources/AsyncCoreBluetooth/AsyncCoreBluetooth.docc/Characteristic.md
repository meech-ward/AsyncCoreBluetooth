# ``AsyncCoreBluetooth/Characteristic``

A service attribute that can expose a value, supported operations, and descriptors.

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

## Overview

Use ``properties`` to choose supported operations. For a one-time reading, call
``Peripheral/readValue(for:)->Data`` while notifications are off. With notifications
enabled, read ``value`` for the last successful sample or get `value.stream` to
follow updates. The stream replays a cached value if present. See <doc:AsyncObservable>.

Discovering another characteristic on the same live service leaves your first
handle intact. You can still observe ``isNotifying``, receive data or disable
notifications on the first handle with ``Peripheral/setNotifyValue(_:for:)``.
Rediscover both after disconnect or service invalidation.

## Topics

### Identity and capabilities

- ``uuid``
- ``properties``
- ``service``
- ``isValid``

### State and updates

- ``value``
- ``error``
- ``isNotifying``
