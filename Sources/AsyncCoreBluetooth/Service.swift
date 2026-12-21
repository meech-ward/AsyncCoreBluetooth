import AsyncObservable
import CoreBluetooth
import CoreBluetoothMock
import os

/// One instance of a Bluetooth service in a peripheral's current connection.
///
/// Discover a service with ``Peripheral/discoverService(_:)``. Its ``characteristics``
/// collection keeps distinct instances with the same UUID. Rediscovering the
/// same live instance preserves the handle. Discover the service again after
/// invalidation or reconnection.
public actor Service: Identifiable {
  /// The Bluetooth type of the service. Several services can have the same type.
  @MainActor
  public let uuid: CBMUUID

  /// Whether the service provides primary functionality.
  @MainActor
  public let isPrimary: Bool

  /// The peripheral this service belongs to.
  public internal(set) weak var peripheral: Peripheral?

  /// The characteristics discovered so far, or nil before discovery or after invalidation.
  @MainActor
  public var characteristics: some AsyncObservableReadOnly<[Characteristic]?> { _characteristics }

  /// Whether this handle belongs to a live service.
  public nonisolated var isValid: Bool { validity.withLock { $0 } }

  let service: CBMService
  private let validity = OSAllocatedUnfairLock(initialState: true)
  private let _characteristics = BluetoothState<[Characteristic]?>(nil)

  init(service: CBMService, peripheral: Peripheral?) {
    self.uuid = service.uuid
    self.isPrimary = service.isPrimary
    self.service = service
    self.peripheral = peripheral
  }

  // Peripheral is the only writer. Apply a whole callback without suspending
  // between updating the cache and resuming the caller.
  nonisolated var currentCharacteristics: [Characteristic] { _characteristics.current ?? [] }

  nonisolated func setCharacteristics(_ characteristics: [Characteristic]) {
    guard isValid else { return }
    _characteristics.update(characteristics)
  }

  nonisolated func invalidate(_: any Error) {
    guard isValid else { return }
    validity.withLock { $0 = false }
    _characteristics.update(nil)
  }
}
