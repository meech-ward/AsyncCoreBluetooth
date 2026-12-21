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
  public enum RestorationError: Error, Equatable {
    case missingIdentifier, alreadyStarted, alreadyRequested, alreadyConsumed, notRestored
  }

  /// Reserve one already-subscribed path before start(). The caller must know
  /// the saved peripheral ID. Keep the central alive and use one consuming task.
  ///
  /// The first iterator claims the reserved packets. Another iterator fails
  /// with alreadyConsumed. Use Peripheral.notifications for other readers.
  /// Cancelling a pending or buffered next() throws CancellationError.
  ///
  /// Leaving the loop removes the reader even if the app keeps this sequence.
  /// Notifications inherited from iOS stay on. If the library enables them
  /// after a reconnect, the last reader leaving requests a disable.
  /// Use setNotifyValue on the connection for explicit control.
  ///
  /// Registration is eager, even if iteration begins later. Hold early
  /// packets until discovery verifies the same unique native subscription.
  /// A cold launch or absent subscription throws notRestored on iteration.
  /// A missing or ambiguous attribute reports the corresponding discovery error.
  /// A full staging buffer fails without releasing any unverified packets.
  ///
  /// After adoption, follow the same live updates and system reconnects as
  /// Peripheral.notifications. Ordinary readers never get the startup prefix.
  /// No scan, connect, read or initial enable is issued to recreate a missing path.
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
