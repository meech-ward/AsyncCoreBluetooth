internal import AsyncObservable
import CoreBluetooth
import os

/// One instance of a Bluetooth service in a peripheral's current connection.
///
/// Discover a service with ``Peripheral/Connection/discoverService(_:)``. Use its
/// ``characteristics`` and ``includedServices`` collections to keep distinct
/// instances of the same UUID. Rediscovery of the same live instance preserves
/// the handle. Discover the service again after invalidation or reconnection.
@BluetoothActor public final class Service: Identifiable {
  /// The Bluetooth type of the service. Several services can have the same type.
  public nonisolated let uuid: BluetoothUUID

  /// Whether the service provides primary functionality.
  public nonisolated let isPrimary: Bool

  /// The peripheral this service belongs to.
  public internal(set) weak var peripheral: Peripheral?

  /// The characteristics discovered so far, or nil before discovery or after invalidation.
  public nonisolated let characteristics: BluetoothState<[Characteristic]?>

  /// The services referenced by this service, or nil before discovery or after invalidation.
  ///
  /// Call ``Peripheral/Connection/discoverIncludedServices(_:for:)`` to populate this list.
  public nonisolated let includedServices: BluetoothState<[Service]?>

  /// Whether this handle belongs to a live service.
  public nonisolated var isValid: Bool { validity.withLock { $0 } }

  let service: CBService
  private let validity = OSAllocatedUnfairLock(initialState: true)

  private init(
    service: CBService,
    peripheral: Peripheral?,
    characteristics: BluetoothState<[Characteristic]?>,
    includedServices: BluetoothState<[Service]?>
  ) {
    self.uuid = BluetoothUUID(service.uuid)
    self.isPrimary = service.isPrimary
    self.service = service
    self.peripheral = peripheral
    self.characteristics = characteristics
    self.includedServices = includedServices
  }

  // Peripheral is the only writer. Apply a whole callback without suspending
  // between updating the cache and resuming the caller.
  nonisolated var currentCharacteristics: [Characteristic] { characteristics.current ?? [] }
  nonisolated var currentIncludedServices: [Service] { includedServices.current ?? [] }

  // Non-Sendable. Kept only in the owning peripheral's registry.
  // The public handle never retains this record.
  final class Publication {
    let handle: Service
    private let _characteristics = Writer<[Characteristic]?>(nil)
    private let _includedServices = Writer<[Service]?>(nil)

    @BluetoothActor init(service: CBService, peripheral: Peripheral?) {
      handle = Service(
        service: service,
        peripheral: peripheral,
        characteristics: BluetoothState(_characteristics.feed),
        includedServices: BluetoothState(_includedServices.feed)
      )
    }

    deinit { invalidate(PeripheralOperationError.invalidated) }

    func setCharacteristics(_ characteristics: [Characteristic]) {
      guard handle.isValid else { return }
      _characteristics.send(characteristics)
    }

    func setIncludedServices(_ services: [Service]) {
      guard handle.isValid else { return }
      _includedServices.send(services)
    }

    func invalidate(_: any Error) {
      guard handle.isValid else { return }
      handle.validity.withLock { $0 = false }
      _characteristics.send(nil)
      _includedServices.send(nil)
    }
  }
}
