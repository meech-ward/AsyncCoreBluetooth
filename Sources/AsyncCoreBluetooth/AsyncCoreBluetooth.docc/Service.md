# ``AsyncCoreBluetooth/Service``

A primary or secondary service that groups characteristics and can reference other services.

@Metadata {
    @DocumentationExtension(mergeBehavior: override)
}

## Overview

Discover a service with ``Peripheral/discoverService(_:)``. Rediscovery preserves
a handle while it refers to the same live service. If a device offers multiple
instances of the same type, use ``Peripheral/discoverServiceInstances(_:)``.

``Peripheral/discoverIncludedServices(_:for:)`` is a legacy placeholder and does nothing.

For simulated peripherals built with `CBMServiceMock`, set `includedServices: []`
and `characteristics: []` for empty lists. The mock can omit a discovery callback
if the corresponding list is nil.

## Topics

### Identity

- ``uuid``
- ``isPrimary``
- ``isValid``
- ``peripheral``

### Discovered attributes

- ``characteristics``
