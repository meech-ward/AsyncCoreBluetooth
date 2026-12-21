import AsyncObservable
import CoreBluetooth
import CoreBluetoothMock
import os

/// One instance of a remote characteristic for the lifetime of its service.
public actor Characteristic: Identifiable {
  /// The Bluetooth type of the characteristic. Several characteristics can have the same type.
  @MainActor
  public let uuid: CBMUUID

  /// The service this characteristic belongs to.
  public internal(set) weak var service: Service?

  /// The underlying CoreBluetoothMock characteristic. Use the peripheral's
  /// operations to keep requests coordinated with the delegate.
  public let characteristic: CBMCharacteristic

  /// The operations this characteristic supports, such as reading and notifying.
  public let properties: CBCharacteristicProperties

  /// The last successfully received value, preserved if a later read fails.
  /// The stream replays a cached value if present.
  @MainActor
  public var value: some AsyncObservableUnwrappedStreamReadOnly<Data> { _value }

  /// The latest read, write, notification or invalidation error.
  @MainActor
  public var error: some AsyncObservableReadOnly<Error?> { _error }

  /// Whether the device has enabled notifications or indications.
  @MainActor
  public var isNotifying: some AsyncObservableReadOnly<Bool> { _isNotifying }

  /// Whether this handle belongs to a live service.
  public nonisolated var isValid: Bool { validity.withLock { $0 } }

  private let validity = OSAllocatedUnfairLock(initialState: true)
  private let _value = BluetoothReading<Data>(nil)
  private let _error = BluetoothState<Error?>(nil)
  private let _isNotifying: BluetoothState<Bool>

  init(characteristic: CBMCharacteristic, service: Service?, isNotifying: Bool = false) {
    self.uuid = characteristic.uuid
    self.characteristic = characteristic
    self.properties = characteristic.properties
    self.service = service
    self._isNotifying = BluetoothState(isNotifying)
  }

  nonisolated func update(result: Result<Data, Error>) {
    guard isValid else { return }
    switch result {
    case .success(let value):
      _value.update(value)
      _error.update(nil)
    case .failure(let error):
      _error.update(error)
    }
  }

  nonisolated var notifying: Bool { _isNotifying.current }

  nonisolated func update(isNotifying: Bool, error: (any Error)? = nil) {
    guard isValid else { return }
    _isNotifying.update(isNotifying)
    _error.update(error)
  }

  nonisolated func update(writeError: (any Error)?) {
    guard isValid else { return }
    _error.update(writeError)
  }

  nonisolated func invalidate(_ error: any Error) {
    guard isValid else { return }
    validity.withLock { $0 = false }
    _isNotifying.update(false)
    _error.update(error)
  }
}
