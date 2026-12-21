import DequeModule
import Foundation
import Synchronization

/// Errors detected before issuing a Bluetooth command or while managing a session.
/// Errors from Core Bluetooth are passed through to callers unchanged.
public enum PeripheralOperationError: Error, Equatable, Sendable {
  /// Connect the peripheral before issuing commands.
  case notConnected
  /// Rediscover the attribute. Its old handle has expired or belongs to another peripheral.
  case invalidated
  /// A value callback could be a notification. Observe packets or disable notifications first.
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
  /// Core Bluetooth reported a successful open without supplying a channel.
  case missingL2CAPChannel
}

// The cancellation handler can run off the radio actor. Publish the request
// immediately so a queued command can see it before its cleanup task runs.
final class OperationID: Hashable, Sendable {
  private enum State: UInt8, AtomicRepresentable { case pending, cancelled, committed }
  private let state = Atomic(State.pending)

  // Committing wins permission to call the adapter. Cancelling an issued
  // operation can still release its waiter without undoing that permission.
  func commit() -> Bool {
    state.compareExchange(expected: .pending, desired: .committed, ordering: .acquiringAndReleasing).exchanged
  }

  func requestCancellation() {
    _ = state.compareExchange(expected: .pending, desired: .cancelled, ordering: .acquiringAndReleasing)
  }

  static func == (lhs: OperationID, rhs: OperationID) -> Bool { lhs === rhs }
  func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

typealias PeripheralOperationQueue<Value: Sendable> = PendingReplies<Peripheral, Value>

/// Owned exclusively by a Peripheral. Core Bluetooth supplies no request IDs, so
/// only one request for a given native attribute and callback may run at a time.
@BluetoothActor final class PendingReplies<Receiver: AnyObject, Value: Sendable> {
  private struct Request {
    let id: OperationID
    var continuation: CheckedContinuation<Value, Error>?
    let start: @BluetoothActor (Receiver) -> Void
    var issuedAfter: UInt64?
  }

  private var requests: [ObjectIdentifier: Deque<Request>] = [:]

  func hasPending(for target: AnyObject) -> Bool {
    requests[ObjectIdentifier(target)] != nil
  }

  /// True when the owner should try to issue a first command.
  func append(
    _ id: OperationID,
    for target: ObjectIdentifier,
    continuation: CheckedContinuation<Value, Error>,
    start: @escaping @BluetoothActor (Receiver) -> Void
  ) -> Bool {
    requests[target, default: []].append(Request(id: id, continuation: continuation, start: start))
    return requests[target]?.count == 1
  }

  func issueNext(for target: ObjectIdentifier, after sequence: UInt64, on receiver: Receiver) {
    while let next = requests[target]?.first, next.issuedAfter == nil {
      guard next.id.commit() else {
        cancel(next.id, for: target)
        continue
      }
      // A buffered duplicate captured before this command cannot acknowledge it.
      requests[target]?[0].issuedAfter = sequence
      next.start(receiver)
      return
    }
  }

  func cancel(_ id: OperationID, for target: ObjectIdentifier) {
    guard let index = requests[target]?.firstIndex(where: { $0.id == id }) else { return }
    let continuation = requests[target]?[index].continuation
    if index == 0, requests[target]?[index].issuedAfter != nil {
      // An issued command cannot be withdrawn. Consume its eventual reply before
      // issuing the next one, even though its caller can leave immediately.
      requests[target]?[index].continuation = nil
    }
    else {
      requests[target]?.remove(at: index)
      if requests[target]?.isEmpty == true { requests[target] = nil }
    }
    continuation?.resume(throwing: CancellationError())
  }

  /// Only a callback captured after submission can answer this request.
  func hasIssued(for target: AnyObject, before sequence: UInt64) -> Bool {
    guard let issued = requests[ObjectIdentifier(target)]?.first?.issuedAfter else { return false }
    return issued < sequence
  }

  /// An open channel whose caller left needs explicit cleanup.
  func isCancelled(for target: AnyObject, sequence: UInt64) -> Bool {
    hasIssued(for: target, before: sequence) && requests[ObjectIdentifier(target)]?.first?.continuation == nil
  }

  /// True when the owner should revisit this target after the callback batch.
  func complete(for target: ObjectIdentifier, sequence: UInt64, with result: Result<Value, Error>) -> Bool {
    guard let first = requests[target]?.first, let issued = first.issuedAfter, issued < sequence else { return false }
    requests[target]?.removeFirst()
    let more = requests[target]?.isEmpty == false
    if !more { requests[target] = nil }
    first.continuation?.resume(with: result)
    return more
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
    checking session: Session,
    start: @escaping @BluetoothActor (Peripheral) -> Void
  ) async throws -> Value {
    let key = ObjectIdentifier(target)
    return try await waitForOperation(in: session) { id, continuation in
      cancellations[id] = { queue.cancel(id, for: key) }
      if queue.append(id, for: key, continuation: continuation, start: start) {
        issueNext(queue, for: key)
      }
    }
  }

  func complete<Value: Sendable>(
    _ queue: PeripheralOperationQueue<Value>,
    for target: AnyObject,
    with result: Result<Value, Error>
  ) {
    let key = ObjectIdentifier(target)
    guard queue.complete(for: key, sequence: callbackSequence, with: result) else { return }
    // Apply invalidations already captured in this batch before issuing the next command.
    deferredStarts.append { self.issueNext(queue, for: key) }
  }

  private func issueNext<Value: Sendable>(_ queue: PeripheralOperationQueue<Value>, for key: ObjectIdentifier) {
    guard let adapter = peripheralDelegate, adapter.canIssueCommands,
      _connectionState.current == .connected
    else { return }
    queue.issueNext(for: key, after: adapter.sequence, on: self)
  }

  func waitForOperation<Value: Sendable>(
    in session: Session,
    _ register: (OperationID, CheckedContinuation<Value, Error>) -> Void
  ) async throws -> Value {
    let id = OperationID()
    defer { cancellations[id] = nil }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        // The registration turn covers queued commands and writes without response.
        // Session teardown fails the pending work before any replacement can start.
        guard link.current.session == session, peripheralDelegate?.canIssueCommands == true else {
          continuation.resume(throwing: PeripheralOperationError.invalidated)
          return
        }
        register(id, continuation)
      }
    } onCancel: {
      id.requestCancellation()
      Task { await self.cancelOperation(id) }
    }
  }

  private func cancelOperation(_ id: OperationID) {
    if let cancel = cancellations.removeValue(forKey: id) {
      cancel()
    }
    else if let index = pendingWrites.firstIndex(where: { $0.id == id }) {
      pendingWrites.remove(at: index).continuation.resume(throwing: CancellationError())
    }
  }
}
