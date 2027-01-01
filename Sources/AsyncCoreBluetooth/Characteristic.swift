internal import AsyncObservable
import CoreBluetooth
import os

/// One instance of a remote characteristic for the lifetime of its service.
///
/// Use ``value`` for the last successful reading. To record each new arrival,
/// including repeated payloads, subscribe to ``packets(capacity:)`` before
/// requesting a read or enabling notifications.
@BluetoothActor public final class Characteristic: Identifiable {
  /// The Bluetooth type of the characteristic. Several characteristics can have the same type.
  public nonisolated let uuid: BluetoothUUID

  /// The service this characteristic belongs to.
  public internal(set) weak var service: Service?

  package let characteristic: CBCharacteristic
  weak var notificationGroup: NotificationGroup?
  // A switch found on at discovery (for example after restoration) belongs to
  // its original owner. A reader can listen until that switch is turned off.
  var inheritedNotifications: Bool
  // Core Bluetooth can still report "on" after a failed disable while no
  // longer delivering packets. Unrelated writes and values clear error.current.
  var notificationFailure: (any Error)?
  var requestedNotifications = false

  /// The operations this characteristic supports, such as reading and notifying.
  public nonisolated let properties: CBCharacteristicProperties

  /// The last successfully received value, preserved if a later read fails.
  public nonisolated let value: BluetoothState<Data?>

  /// The error on the most recent value, notification-state or acknowledged
  /// write callback, or the reason this handle became invalid. A successful
  /// callback clears the error. Local rejections and unacknowledged writes
  /// never publish here. Use the individual operation for its result.
  public nonisolated let error: BluetoothState<Error?>

  /// The last notification or indication state reported by Core Bluetooth.
  /// A failed disable can leave this true while no packets arrive. For manual
  /// delivery, explicitly enable again. To resume managed delivery, see <doc:Notifications>.
  public nonisolated let isNotifying: BluetoothState<Bool>

  /// The descriptors found by ``Peripheral/Connection/discoverDescriptors(for:)``,
  /// or nil before discovery or after invalidation.
  public nonisolated let descriptors: BluetoothState<[Descriptor]?>

  /// Whether this handle belongs to a live service.
  public nonisolated var isValid: Bool { listeners.withLock { $0 != nil } }

  private init(
    characteristic: CBCharacteristic,
    service: Service?,
    value: BluetoothState<Data?>,
    error: BluetoothState<Error?>,
    isNotifying: BluetoothState<Bool>,
    descriptors: BluetoothState<[Descriptor]?>
  ) {
    self.uuid = BluetoothUUID(characteristic.uuid)
    self.characteristic = characteristic
    self.properties = characteristic.properties
    self.service = service
    self.value = value
    self.error = error
    self.isNotifying = isNotifying
    inheritedNotifications = isNotifying.current
    self.descriptors = descriptors
  }

  deinit {
    finishPackets()
  }

  /// Errors that end one packet subscription without affecting other listeners.
  public enum PacketError: Error, Equatable {
    /// The reader did not consume its buffered packets fast enough.
    case overflow
    /// The requested packet capacity must be positive.
    case invalidCapacity
  }

  private typealias Listener = AsyncThrowingStream<Data, any Error>.Continuation

  // Only the peripheral publishes. Registration and cancellation can happen
  // from any executor. A nil registry prevents registration after invalidation.
  private let listeners = OSAllocatedUnfairLock<[UUID: Listener]?>(initialState: [:])

  /// Subscribes immediately to successful reads and notifications as the peripheral processes them.
  ///
  /// Each call creates an independent stream with no replay. Equal payloads are
  /// separate packets in callback order. Failed reads update ``error`` and produce no packet.
  /// Starting or stopping a reader has no effect on the device's notification setting.
  ///
  /// ```swift
  /// let packets = characteristic.packets(capacity: 128)
  /// try await connection.setNotifyValue(true, for: characteristic)
  /// for try await data in packets {
  ///   print(data)
  /// }
  /// ```
  ///
  /// A slow reader drains its buffered packets and then throws ``PacketError/overflow``.
  /// Nonpositive capacities fail with ``PacketError/invalidCapacity``. If the peripheral's
  /// callback queue overflows, every active reader throws ``PeripheralOperationError/callbackOverflow``.
  /// Readers drain accepted packets before a link error or service invalidation is thrown.
  /// A clean local disconnect finishes normally. A system reconnect requires a new handle.
  /// Registering on an expired handle throws ``PeripheralOperationError/invalidated``.
  /// Cancel a task waiting for a packet or release its stream and iterator to unsubscribe.
  public nonisolated func packets(capacity: Int = 64) -> AsyncThrowingStream<Data, any Error> {
    guard capacity > 0 else {
      return AsyncThrowingStream { $0.finish(throwing: PacketError.invalidCapacity) }
    }
    let (stream, listener) = AsyncThrowingStream<Data, any Error>.makeStream(
      bufferingPolicy: .bufferingOldest(capacity)
    )
    let id = UUID()
    listener.onTermination = { [weak self] _ in
      self?.listeners.withLock { $0?[id] = nil }
    }
    let registered = listeners.withLock { listeners in
      guard listeners != nil else { return false }
      listeners?[id] = listener
      return true
    }
    if !registered { listener.finish(throwing: PeripheralOperationError.invalidated) }
    return stream
  }

  private nonisolated func finishPackets(throwing error: (any Error)? = nil) {
    let active = listeners.withLock { listeners in
      defer { listeners = nil }
      return listeners
    }
    // finish() can run onTermination synchronously and take the same lock.
    guard let active else { return }
    for listener in active.values { listener.finish(throwing: error) }
  }

  nonisolated var notifying: Bool { isNotifying.current }

  // Non-Sendable. Kept only in the owning peripheral's registry.
  // The public handle never retains this record.
  final class Publication {
    let handle: Characteristic
    private let _value = Writer<Data?>(nil)
    private let _error = Writer<Error?>(nil)
    private let _isNotifying: Writer<Bool>
    private let _descriptors = Writer<[Descriptor]?>(nil)

    @BluetoothActor init(characteristic: CBCharacteristic, service: Service?, isNotifying: Bool = false) {
      _isNotifying = Writer(isNotifying)
      handle = Characteristic(
        characteristic: characteristic,
        service: service,
        value: BluetoothState(_value.feed),
        error: BluetoothState(_error.feed),
        isNotifying: BluetoothState(_isNotifying.feed),
        descriptors: BluetoothState(_descriptors.feed)
      )
    }

    deinit {
      let error = PeripheralOperationError.invalidated
      invalidate(error, packetError: error)
    }

    func update(result: Result<Data, Error>) {
      guard let active = handle.listeners.withLock({ $0 }) else { return }
      switch result {
      case .success(let value):
        _value.send(value)
        _error.send(nil)
        for listener in active.values {
          switch listener.yield(value) {
          case .enqueued, .terminated: break
          case .dropped: listener.finish(throwing: PacketError.overflow)
          @unknown default: listener.finish(throwing: PacketError.overflow)
          }
        }
      case .failure(let error):
        _error.send(error)
      }
    }

    func update(isNotifying: Bool, error: (any Error)? = nil) {
      guard handle.isValid else { return }
      _isNotifying.send(isNotifying)
      _error.send(error)
    }

    func update(writeError: (any Error)?) {
      guard handle.isValid else { return }
      _error.send(writeError)
    }

    func setDescriptors(_ descriptors: [Descriptor]) {
      guard handle.isValid else { return }
      _descriptors.send(descriptors)
    }

    func invalidate(_ error: any Error, packetError: (any Error)?) {
      guard handle.isValid else { return }
      _isNotifying.send(false)
      _descriptors.send(nil)
      _error.send(error)
      handle.finishPackets(throwing: packetError)
    }
  }
}
