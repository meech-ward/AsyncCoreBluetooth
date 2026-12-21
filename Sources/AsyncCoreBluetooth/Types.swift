import CoreBluetooth

public typealias PeripheralBLEState = CBPeripheralState

public enum AsyncCoreBluetoothError: Error {
  case unexpectedNilData  // should never happen
}

public enum CentralManagerError: Error {
  case alreadyScanning
  case notPoweredOn
  case connectionEventsUnavailable
}

public enum PeripheralConnectionError: String, Error {
  // disconnected while continuations were working on things, like reading, writing, notifying, discovering services and characteristics
  case disconnectedWhileWorking
}

public enum ServiceError: Error {
  case unableToFindServices
}

public enum CharacteristicError: LocalizedError {
  case unableToFindCharacteristics

  public var errorDescription: String? {
    NSLocalizedString("Unable to find characteristics", comment: "")
  }
}

public enum AdvertisementDataValue: Sendable {
  case localName(key: String, value: String)
  case manufacturerData(key: String, value: Data)
  case serviceData(key: String, value: [BluetoothUUID: Data])
  case serviceUUIDs(key: String, value: [BluetoothUUID])
  case overflowServiceUUIDs(key: String, value: [BluetoothUUID])
  case txPowerLevel(key: String, value: NSNumber)
  case isConnectable(key: String, value: NSNumber)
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
