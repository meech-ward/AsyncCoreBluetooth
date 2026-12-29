import CoreBluetooth
import CoreBluetoothMock

extension CBMCentralManager: @retroactive @unchecked Sendable {}
extension CBMCharacteristic: @retroactive @unchecked Sendable {}
extension CBMService: @retroactive @unchecked Sendable {}
extension CBMUUID: @retroactive @unchecked Sendable {}
extension CBML2CAPChannel: @retroactive @unchecked Sendable {}


/// The underlying CoreBluetoothMock peripheral state. Use ``PeripheralConnectionState`` to distinguish failed attempts.
public typealias PeripheralBLEState = CBMPeripheralState

/// Errors retained for compatibility with earlier releases.
public enum AsyncCoreBluetoothError: Error {
  /// Legacy cancellation case. A cancelled operation now throws `CancellationError`.
  case taskCancelled
  /// The callback supplied neither a characteristic value nor an error.
  case unexpectedNilData  // should never happen
}

/// Reasons a scan could not start.
public enum CentralManagerError: Error {
  /// This manager has an active scan. Stop it before starting another.
  case alreadyScanning
  /// Wait for the manager to report `.poweredOn` before scanning.
  case notPoweredOn
}

/// Connection errors from peripheral operations.
public enum PeripheralConnectionError: String, Error {
  /// Legacy case. The connection stream reports ``PeripheralConnectionState/failedToConnect(_:)``.
  case failedToConnect
  // disconnected while continuations were working on things, like reading, writing, notifying, discovering services and characteristics
  /// The device disconnected while an operation was pending.
  case disconnectedWhileWorking
}

/// The underlying CoreBluetoothMock descriptor type.
public typealias Descriptor = CBMDescriptor

/// Errors from service discovery.
public enum ServiceError: Error {
  /// Discovery returned no result or the requested service was missing.
  case unableToFindServices
}

/// Errors from characteristic discovery.
public enum CharacteristicError: LocalizedError {
  /// Discovery returned no result or the requested characteristic was missing.
  case unableToFindCharacteristics
  /// Legacy case retained for callers that check for a missing parent service.
  case unableToFindCharacteristicService

  /// A localized description of the discovery failure.
  public var errorDescription: String? {
    switch self {
    case .unableToFindCharacteristics:
      return NSLocalizedString("Unable to find characteristics", comment: "")
    case .unableToFindCharacteristicService:
      return NSLocalizedString("Unable to find characteristic service", comment: "")
    }
  }
}

/// A typed advertisement field retained for compatibility. For raw advertisement data, use the discovery callback on ``CentralManager/delegate``.
public enum AdvertisementDataValue: Sendable {
  /// The name included in the advertisement. It can differ from the cached device name.
  case localName(key: String, value: String)
  /// Manufacturer-specific bytes.
  case manufacturerData(key: String, value: Data)
  /// Payloads keyed by service UUID.
  case serviceData(key: String, value: [CBMUUID: Data])
  /// The advertised services.
  case serviceUUIDs(key: String, value: [CBMUUID])
  /// Service UUIDs in the advertisement’s overflow area.
  case overflowServiceUUIDs(key: String, value: [CBMUUID])
  /// The advertised transmit power in dBm.
  case txPowerLevel(key: String, value: NSNumber)
  /// Whether the advertisement indicates the device accepts connections.
  case isConnectable(key: String, value: NSNumber)
  /// Services the advertising device wants to find on a peer.
  case solicitedServiceUUIDs(key: String, value: [CBMUUID])

  init?(key: String, value: Any) {
    switch key {
    case CBMAdvertisementDataLocalNameKey:
      guard let value = value as? String else { return nil }
      self = .localName(key: key, value: value)

    case CBMAdvertisementDataManufacturerDataKey:
      guard let value = value as? Data else { return nil }
      self = .manufacturerData(key: key, value: value)

    case CBMAdvertisementDataServiceDataKey:
      guard let value = value as? [CBMUUID: Data] else { return nil }
      self = .serviceData(key: key, value: value)

    case CBMAdvertisementDataServiceUUIDsKey:
      guard let value = value as? [CBMUUID] else { return nil }
      self = .serviceUUIDs(key: key, value: value)

    case CBMAdvertisementDataOverflowServiceUUIDsKey:
      guard let value = value as? [CBMUUID] else { return nil }
      self = .overflowServiceUUIDs(key: key, value: value)

    case CBMAdvertisementDataTxPowerLevelKey:
      guard let value = value as? NSNumber else { return nil }
      self = .txPowerLevel(key: key, value: value)

    case CBMAdvertisementDataIsConnectable:
      guard let value = value as? NSNumber else { return nil }
      self = .isConnectable(key: key, value: value)

    case CBMAdvertisementDataSolicitedServiceUUIDsKey:
      guard let value = value as? [CBMUUID] else { return nil }
      self = .solicitedServiceUUIDs(key: key, value: value)

    default:
      return nil
    }
  }

  var originalValue: Any {
    switch self {
    case .localName(_, let value): return value
    case .manufacturerData(_, let value): return value
    case .serviceData(_, let value): return value
    case .serviceUUIDs(_, let value): return value
    case .overflowServiceUUIDs(_, let value): return value
    case .txPowerLevel(_, let value): return value
    case .isConnectable(_, let value): return value
    case .solicitedServiceUUIDs(_, let value): return value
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
