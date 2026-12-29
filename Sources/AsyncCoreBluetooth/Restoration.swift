import CoreBluetooth
import Foundation
import Synchronization

struct RestorationKey: Hashable {
  let device: UUID
  let path: NotificationPath
}

struct RestorationRequest: Sendable {
  let id = UUID()
  let capacity: Int
  let sink: AsyncThrowingStream<Data, any Error>.Continuation
}

extension CentralManager {
  /// A reservation for notifications at relaunch could not be made or consumed.
  public enum RestorationError: Error, Equatable {
    /// Set a restoration identifier and reserve each subscription once before starting the manager.
    /// Use a single iterator. If iteration throws `notRestored`, choose whether to connect again.
    case missingIdentifier, alreadyStarted, alreadyRequested, alreadyConsumed, notRestored
  }

  /// Reserve early packets from a known subscription before calling `start()`.
  ///
  /// Supply the saved peripheral identifier and keep the manager alive while
  /// reading. Registration happens immediately. The first iterator claims the
  /// packets. A second iterator fails with `alreadyConsumed`. Additional readers
  /// can use `Peripheral.notifications` for subsequent packets.
  ///
  /// The library holds early packets until it verifies the same unique subscription.
  /// A full staging buffer fails without delivering unverified data. A cold launch
  /// or absent subscription throws `notRestored` during iteration. Missing or
  /// ambiguous attributes report the corresponding discovery error. The library
  /// never scans, connects, reads or enables a switch to recreate a missing path.
  ///
  /// After verification the reader follows system reconnects. Cancelling a pending
  /// or buffered `next()` throws `CancellationError`. Leaving the loop removes the
  /// reader even if the app keeps the sequence. An inherited switch stays on.
  /// If the library enables it on a new link, the last reader requests a disable.
  /// Use `setNotifyValue` for explicit control. See <doc:Restoration>.
  public func restoredNotifications(
    for characteristic: BluetoothUUID,
    in service: BluetoothUUID,
    on peripheralID: UUID,
    capacity: Int = 64
  ) throws -> some AsyncSequence<Data, any Error> & Sendable {
    try Task.checkCancellation()
    guard capacity > 0 else { throw Characteristic.PacketError.invalidCapacity }
    guard !hasStarted else { throw RestorationError.alreadyStarted }
    guard hasRestorationIdentifier else { throw RestorationError.missingIdentifier }
    let key = RestorationKey(device: peripheralID, path: .init(service: service, field: characteristic))
    guard restorationRequests[key] == nil else { throw RestorationError.alreadyRequested }

    let (stream, sink) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
    let request = RestorationRequest(capacity: capacity, sink: sink)
    restorationRequests[key] = request
    sink.onTermination = { [weak self, id = request.id] _ in
      Task { @BluetoothActor in self?.cancelRestoration(key, id: id) }
    }
    return RestoredPackets(stream)
  }

  func resolveRestoration(_ devices: [Peripheral]) {
    let requests = restorationRequests
    restorationRequests.removeAll()
    for (key, request) in requests {
      let matches = devices.filter { $0.identifier == key.device }
      guard matches.count == 1, let device = matches.first, case .restoring = device.connectionState.current else {
        request.sink.finish(throwing: RestorationError.notRestored)
        continue
      }
      let group = device.notificationGroups[key.path] ?? NotificationGroup(key.path)
      device.notificationGroups[key.path] = group
      group.reserve(request)
    }
  }
}

// An eager stream must stay alive until the first loop starts. Afterwards only
// the iterator should retain it. This lock protects the single transfer across
// executors. No packet or radio callback passes through it.
private final class RestoredPackets: AsyncSequence, Sendable {
  typealias Stream = AsyncThrowingStream<Data, any Error>
  typealias Element = Data
  private let unclaimed: Mutex<Stream?>

  init(_ stream: Stream) { unclaimed = Mutex(stream) }

  func makeAsyncIterator() -> NotificationSequence.Iterator {
    let stream = unclaimed.withLock { slot in
      defer { slot = nil }
      return slot
    }
    let claimed = stream ?? Stream { $0.finish(throwing: CentralManager.RestorationError.alreadyConsumed) }
    return NotificationSequence.Iterator(stream: claimed)
  }
}
