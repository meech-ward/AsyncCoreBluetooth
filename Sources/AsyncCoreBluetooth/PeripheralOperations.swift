import DequeModule
import Foundation

/// Errors detected before issuing a Bluetooth command or while managing a session.
/// Errors from Core Bluetooth are passed through to callers unchanged.
public enum PeripheralOperationError: Error, Equatable, Sendable {
  /// Connect the peripheral before issuing commands.
  case notConnected
  /// Rediscover the attribute. Its old handle has expired or belongs to another peripheral.
  case invalidated
  /// A value callback could be a notification. Observe `value.stream` or disable notifications first.
  case readWhileNotifying
  /// An unsolicited subscription change interrupted a read. Reconnect and
  /// rediscover before reading this characteristic again.
  case ambiguousRead
  /// Wait for the outstanding read to finish before changing the subscription.
  case readInProgress
  /// Wait for the notification state change before reading or changing it again.
  case notificationChangeInProgress
  /// The characteristic does not advertise the requested operation.
  case unsupportedProperty
  /// Split the data according to the device's protocol before retrying.
  case writeTooLong(maximum: Int)
  /// There are already 256 writes awaiting space in the peripheral's transmit buffer.
  case writeQueueFull
  /// The delegate's ordered callback buffer filled. Disconnect and reconnect to start a new session.
  case callbackOverflow
}

/// Owned exclusively by a Peripheral. Core Bluetooth supplies no request IDs, so
/// only one request for a given native attribute and callback may run at a time.
final class PeripheralOperationQueue<Value: Sendable> {
  private struct Request {
    let id: UUID
    var continuation: CheckedContinuation<Value, Error>?
    let start: (isolated Peripheral) -> Void
    var issuedAfter: UInt64 = .max
  }

  private var requests: [ObjectIdentifier: Deque<Request>] = [:]

  func hasPending(for target: AnyObject) -> Bool {
    requests[ObjectIdentifier(target)] != nil
  }

  fileprivate func append(
    _ id: UUID,
    for target: ObjectIdentifier,
    continuation: CheckedContinuation<Value, Error>,
    start: @escaping (isolated Peripheral) -> Void,
    on peripheral: isolated Peripheral
  ) {
    requests[target, default: []].append(Request(id: id, continuation: continuation, start: start))
    if requests[target]?.count == 1 {
      issueNext(for: target, on: peripheral)
    }
  }

  private func issueNext(for target: ObjectIdentifier, on peripheral: isolated Peripheral) {
    guard let next = requests[target]?.first else {
      requests[target] = nil
      return
    }
    guard let adapter = peripheral.peripheralDelegate, adapter.isAccepting,
      peripheral._connectionState.current == .connected
    else { return }
    // A buffered duplicate captured before this command cannot acknowledge it.
    requests[target]?[0].issuedAfter = adapter.sequence
    next.start(peripheral)
  }

  fileprivate func cancel(_ id: UUID, for target: ObjectIdentifier) {
    guard let index = requests[target]?.firstIndex(where: { $0.id == id }) else { return }
    let continuation = requests[target]?[index].continuation
    if index == 0 {
      // An issued command cannot be withdrawn. Consume its eventual reply before
      // issuing the next one, even though its caller can leave immediately.
      requests[target]?[index].continuation = nil
    }
    else {
      requests[target]?.remove(at: index)
    }
    continuation?.resume(throwing: CancellationError())
  }

  fileprivate func complete(for target: ObjectIdentifier, with result: Result<Value, Error>, on peripheral: isolated Peripheral) {
    guard let first = requests[target]?.first, first.issuedAfter < peripheral.callbackSequence else { return }
    requests[target]?.removeFirst()
    first.continuation?.resume(with: result)
    guard requests[target]?.isEmpty == false else {
      requests[target] = nil
      return
    }
    // Process invalidations already accepted with this acknowledgement
    // before issuing another command against the same handle.
    peripheral.deferredStarts.append {
      self.issueNext(for: target, on: peripheral)
    }
  }

  func fail(for target: ObjectIdentifier, error: Error) {
    guard let pending = requests.removeValue(forKey: target) else { return }
    for request in pending {
      request.continuation?.resume(throwing: error)
    }
  }
}

extension Peripheral {
  func perform<Value: Sendable>(
    _ queue: PeripheralOperationQueue<Value>,
    for target: AnyObject,
    start: @escaping (isolated Peripheral) -> Void
  ) async throws -> Value {
    let key = ObjectIdentifier(target)
    let id = UUID()
    defer { cancellations[id] = nil }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        cancellations[id] = { queue.cancel(id, for: key) }
        queue.append(id, for: key, continuation: continuation, start: start, on: self)
      }
    } onCancel: {
      Task { await self.cancelOperation(id) }
    }
  }

  private func cancelOperation(_ id: UUID) {
    cancellations.removeValue(forKey: id)?()
  }

  func complete<Value: Sendable>(_ queue: PeripheralOperationQueue<Value>, for target: AnyObject, with result: Result<Value, Error>) {
    queue.complete(for: ObjectIdentifier(target), with: result, on: self)
  }
}
