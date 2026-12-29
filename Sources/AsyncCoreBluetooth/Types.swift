import CoreBluetooth

/// The native state reported by Core Bluetooth. Use `connectionState` for a usable session.
public typealias PeripheralBLEState = CBPeripheralState

/// An unexpected response from a Core Bluetooth operation.
public enum AsyncCoreBluetoothError: Error {
  /// The callback supplied neither a value nor an error.
  case unexpectedNilData  // should never happen
}

/// A scan, lookup or system event request could not start or continue.
public enum CentralManagerError: Error {
  /// This manager already has a scan. Share its results or stop it before starting another.
  case alreadyScanning
  /// Check `bleState` for the reason. Wait for `.poweredOn` before trying again.
  case notPoweredOn
  /// System connection event registration is unavailable on this platform.
  case connectionEventsUnavailable
}

/// A link ended while the app was waiting for a result.
public enum PeripheralConnectionError: String, Error {
  // disconnected while continuations were working on things, like reading, writing, notifying, discovering services and characteristics
  /// Reconnect and rediscover the attributes. An interrupted write may have taken effect.
  case disconnectedWhileWorking
}

/// A service lookup failed.
public enum ServiceError: Error {
  /// Discovery returned no usable match. Check the advertised profile and requested service UUID.
  case unableToFindServices
}

/// A characteristic lookup failed.
public enum CharacteristicError: LocalizedError {
  /// Check the requested characteristic UUID and the service instance you searched.
  case unableToFindCharacteristics

  public var errorDescription: String? {
    NSLocalizedString("Unable to find characteristics", comment: "")
  }
}

/// One recognized field in a discovery report, including its original Core Bluetooth key.
public enum AdvertisementDataValue: Sendable {
  /// The name in this advertisement. The system’s cached device name can differ.
  case localName(key: String, value: String)
  /// Manufacturer-specific bytes. Decode them using the device’s protocol.
  case manufacturerData(key: String, value: Data)
  /// Advertised data indexed by service UUID.
  case serviceData(key: String, value: [BluetoothUUID: Data])
  /// Service types listed in the report. Discover services after connecting for a fuller list.
  case serviceUUIDs(key: String, value: [BluetoothUUID])
  /// Additional service UUIDs from the advertisement’s overflow area.
  case overflowServiceUUIDs(key: String, value: [BluetoothUUID])
  /// Advertised transmit power. Use the report’s `rssi` for the received signal strength.
  case txPowerLevel(key: String, value: NSNumber)
  /// Whether the advertisement indicates the peripheral accepts connections.
  case isConnectable(key: String, value: NSNumber)
  /// Service types the advertiser is looking for on other devices.
  case solicitedServiceUUIDs(key: String, value: [BluetoothUUID])

  init?(key: String, value: Any) {
    switch key {
    case CBAdvertisementDataLocalNameKey:
      guard let value = value as? String else { return nil }
      self = .localName(key: key, value: value)

    case CBAdvertisementDataManufacturerDataKey:
      guard let value = value as? Data else { return nil }
      self = .manufacturerData(key: key, value: value)

    case CBAdvertisementDataServiceDataKey:
      guard let value = value as? [CBUUID: Data] else { return nil }
      self = .serviceData(
        key: key,
        value: Dictionary(uniqueKeysWithValues: value.map { (BluetoothUUID($0.key), $0.value) })
      )

    case CBAdvertisementDataServiceUUIDsKey:
      guard let value = value as? [CBUUID] else { return nil }
      self = .serviceUUIDs(key: key, value: value.map(BluetoothUUID.init))

    case CBAdvertisementDataOverflowServiceUUIDsKey:
      guard let value = value as? [CBUUID] else { return nil }
      self = .overflowServiceUUIDs(key: key, value: value.map(BluetoothUUID.init))

    case CBAdvertisementDataTxPowerLevelKey:
      guard let value = value as? NSNumber else { return nil }
      self = .txPowerLevel(key: key, value: value)

    case CBAdvertisementDataIsConnectable:
      guard let value = value as? NSNumber else { return nil }
      self = .isConnectable(key: key, value: value)

    case CBAdvertisementDataSolicitedServiceUUIDsKey:
      guard let value = value as? [CBUUID] else { return nil }
      self = .solicitedServiceUUIDs(key: key, value: value.map(BluetoothUUID.init))

    default:
      return nil
    }
  }

  var originalValue: Any {
    switch self {
    case .localName(_, let value): return value
    case .manufacturerData(_, let value): return value
    case .serviceData(_, let value): return Dictionary(uniqueKeysWithValues: value.map { ($0.key.native, $0.value) })
    case .serviceUUIDs(_, let value): return value.map(\.native)
    case .overflowServiceUUIDs(_, let value): return value.map(\.native)
    case .txPowerLevel(_, let value): return value
    case .isConnectable(_, let value): return value
    case .solicitedServiceUUIDs(_, let value): return value.map(\.native)
    }
  }

  var key: String {
    switch self {
    case .localName(let key, _): return key
    case .manufacturerData(let key, _): return key
    case .serviceData(let key, _): return key
    case .serviceUUIDs(let key, _): return key
    case .overflowServiceUUIDs(let key, _): return key
    case .txPowerLevel(let key, _): return key
    case .isConnectable(let key, _): return key
    case .solicitedServiceUUIDs(let key, _): return key
    }
  }
}
