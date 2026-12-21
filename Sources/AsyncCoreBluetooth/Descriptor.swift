internal import AsyncObservable
import CoreBluetooth
import os

/// A snapshot of the value delivered by Core Bluetooth for a descriptor.
public enum DescriptorValue: Sendable, Equatable {
  /// Raw bytes, including custom descriptor payloads.
  case data(Data)
  /// Text such as a characteristic's user description.
  case string(String)
  /// A numeric value such as a configuration bit field.
  case number(NSNumber)
  /// A collection of Bluetooth UUIDs.
  case uuids([BluetoothUUID])

  /// Copy the value inside the delegate callback, before the next read can overwrite it.
  static func read(_ value: Any?, error: Error?) -> Result<DescriptorValue, Error> {
    if let error { return .failure(error) }
    guard let value else { return .failure(AsyncCoreBluetoothError.unexpectedNilData) }
    return switch value {
    case let data as Data: .success(.data(data))
    case let string as String: .success(.string(string))
    case let number as NSNumber: .success(.number(number))
    case let uuids as [CBUUID]: .success(.uuids(uuids.map(BluetoothUUID.init)))
    default: .failure(DescriptorError.unsupportedValue)
    }
  }
}

/// Errors detected when discovering, interpreting, or writing a descriptor.
public enum DescriptorError: Error, Equatable {
  /// The requested descriptor was absent or discovery supplied no list.
  case unableToFindDescriptors
  /// Core Bluetooth returned an unrecognized descriptor value.
  case unsupportedValue
  /// Use ``Peripheral/Connection/setNotifyValue(_:for:)`` to configure notifications.
  case clientConfigurationWrite
}

/// One descriptor of a characteristic during a single connection.
///
/// Read the descriptor with `connection.readValue(for: descriptor)`. A successful
/// write acknowledges the operation. Read again to refresh the cached value.
@BluetoothActor public final class Descriptor: Identifiable {
  /// The Bluetooth type of this descriptor.
  public nonisolated let uuid: BluetoothUUID

  /// The characteristic this descriptor belongs to.
  public private(set) weak var characteristic: Characteristic?

  /// The last successful read, retained if the next operation fails.
  public nonisolated let value: BluetoothState<DescriptorValue?>

  /// The latest read, write or invalidation error.
  public nonisolated let error: BluetoothState<Error?>

  /// Whether this handle belongs to a live characteristic.
  public nonisolated var isValid: Bool { validity.withLock { $0 } }

  private let validity = OSAllocatedUnfairLock(initialState: true)

  private init(
    uuid: CBUUID,
    characteristic: Characteristic,
    value: BluetoothState<DescriptorValue?>,
    error: BluetoothState<Error?>
  ) {
    self.uuid = BluetoothUUID(uuid)
    self.characteristic = characteristic
    self.value = value
    self.error = error
  }

  // Non-Sendable. Kept only in the owning peripheral's registry.
  // The public handle never retains this record.
  final class Publication {
    let handle: Descriptor
    private let _value = Writer<DescriptorValue?>(nil)
    private let _error = Writer<Error?>(nil)

    @BluetoothActor init(uuid: CBUUID, characteristic: Characteristic) {
      handle = Descriptor(
        uuid: uuid,
        characteristic: characteristic,
        value: BluetoothState(_value.feed),
        error: BluetoothState(_error.feed)
      )
    }

    deinit { invalidate(PeripheralOperationError.invalidated) }

    func update(result: Result<DescriptorValue, Error>) {
      guard handle.isValid else { return }
      switch result {
      case .success(let value):
        _value.send(value)
        _error.send(nil)
      case .failure(let error):
        _error.send(error)
      }
    }

    func update(writeError: (any Error)?) {
      guard handle.isValid else { return }
      _error.send(writeError)
    }

    func invalidate(_ error: any Error) {
      guard handle.isValid else { return }
      handle.validity.withLock { $0 = false }
      _error.send(error)
    }
  }
}
