import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth

private enum Failure: Error { case rejected }

@BluetoothActor private final class Recorder {
  let replies = PendingReplies<Recorder, Int>()
  var issued: [Int] = []

  // Return only when the real checked continuation has been registered.
  func submit(
    _ command: Int,
    to key: ObjectIdentifier,
    after captured: UInt64,
    id: OperationID = OperationID()
  ) async throws -> Task<Int, Error> {
    var task: Task<Int, Error>?
    await withCheckedContinuation { registered in
      task = Task {
        try await withCheckedThrowingContinuation { reply in
          if replies.append(id, for: key, continuation: reply, start: { $0.issued.append(command) }) {
            replies.issueNext(for: key, after: captured, on: self)
          }
          registered.resume()
        }
      }
    }
    return try #require(task)
  }
}

@BluetoothActor
struct PendingRepliesTests {
  private func attribute() -> CBMutableCharacteristic {
    CBMutableCharacteristic(type: CBUUID(string: "2A19"), properties: .read, value: nil, permissions: .readable)
  }

  @Test("Same UUID, independent replies. A failure advances only its own queue")
  func instances() async throws {
    let a = attribute()
    let b = attribute()
    let ka = ObjectIdentifier(a)
    let kb = ObjectIdentifier(b)
    #expect(a.uuid == b.uuid && ka != kb)
    let r = Recorder()
    let q = r.replies
    let first = try await r.submit(1, to: ka, after: 0)
    let second = try await r.submit(2, to: ka, after: 0)
    let sibling = try await r.submit(3, to: kb, after: 0)
    #expect(r.issued == [1, 3])
    #expect(!q.complete(for: kb, sequence: 1, with: .success(30)))
    #expect(q.complete(for: ka, sequence: 2, with: .failure(Failure.rejected)))
    #expect(!q.hasPending(for: b) && q.hasPending(for: a))
    #expect(r.issued == [1, 3])
    q.issueNext(for: ka, after: 2, on: r)
    #expect(!q.complete(for: ka, sequence: 3, with: .success(20)))
    #expect(try await sibling.value == 30)
    await #expect(throws: Failure.rejected) { try await first.value }
    #expect(try await second.value == 20)
    #expect(r.issued == [1, 3, 2])
    #expect(!q.hasPending(for: a))
  }

  @Test("An issued cancellation consumes its reply. A waiting cancellation sends nothing")
  func cancellation() async throws {
    let a = attribute()
    let k = ObjectIdentifier(a)
    let r = Recorder()
    let q = r.replies
    let sent = OperationID()
    let waiting = OperationID()
    let first = try await r.submit(1, to: k, after: 7, id: sent)
    let second = try await r.submit(2, to: k, after: 7, id: waiting)
    let last = try await r.submit(3, to: k, after: 7)
    q.cancel(waiting, for: k)
    q.cancel(sent, for: k)
    await #expect(throws: CancellationError.self) { try await first.value }
    await #expect(throws: CancellationError.self) { try await second.value }
    #expect(!q.isCancelled(for: a, sequence: 7))
    #expect(q.isCancelled(for: a, sequence: 8))
    #expect(r.issued == [1])
    #expect(q.complete(for: k, sequence: 8, with: .success(10)))
    // One duplicate surfaces before draining. Another was already captured when 3 began.
    #expect(!q.complete(for: k, sequence: 9, with: .success(11)))
    q.issueNext(for: k, after: 10, on: r)
    #expect(!q.complete(for: k, sequence: 10, with: .success(12)))
    #expect(q.hasPending(for: a))
    #expect(!q.complete(for: k, sequence: 11, with: .success(30)))
    #expect(try await last.value == 30)
    #expect(r.issued == [1, 3])
    #expect(!q.hasPending(for: a))
  }

  @Test("Invalidation after a reply discards the next command before deferred issuance")
  func invalidation() async throws {
    let a = attribute()
    let k = ObjectIdentifier(a)
    let r = Recorder()
    let q = r.replies
    let first = try await r.submit(1, to: k, after: 0)
    let next = try await r.submit(2, to: k, after: 0)
    #expect(q.complete(for: k, sequence: 1, with: .success(10)))
    q.fail(for: k, error: PeripheralOperationError.invalidated)
    q.issueNext(for: k, after: 2, on: r)
    #expect(try await first.value == 10)
    await #expect(throws: PeripheralOperationError.invalidated) { try await next.value }
    #expect(r.issued == [1])
    #expect(!q.hasPending(for: a))
  }

  @Test("A deferred head is still cancellable before its command starts")
  func deferredCancellation() async throws {
    let a = attribute()
    let k = ObjectIdentifier(a)
    let r = Recorder()
    let q = r.replies
    let deferred = OperationID()
    let first = try await r.submit(1, to: k, after: 0)
    let next = try await r.submit(2, to: k, after: 0, id: deferred)
    let last = try await r.submit(3, to: k, after: 0)
    #expect(q.complete(for: k, sequence: 1, with: .success(10)))
    q.cancel(deferred, for: k)
    q.issueNext(for: k, after: 1, on: r)
    q.issueNext(for: k, after: 1, on: r)
    #expect(r.issued == [1, 3])
    #expect(!q.complete(for: k, sequence: 2, with: .success(30)))
    // Fail a left-over request instead of hanging if a cancelled command ran.
    q.fail(for: k, error: PeripheralOperationError.invalidated)
    #expect(try await first.value == 10)
    await #expect(throws: CancellationError.self) { try await next.value }
    #expect(try await last.value == 30)
    #expect(!q.hasPending(for: a))
  }
}
