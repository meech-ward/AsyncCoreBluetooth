internal import AsyncObservable
import CoreBluetooth

extension CentralManager {
  /// Join or start one attempt. Cancelling this wait leaves the connection alone.
  /// Omit options to accept the current configuration. Explicit options must
  /// match a known request. A positive start delay requires a new attempt.
  /// A result identifies the session at success. A later operation can reject it.
  public func connect(_ peripheral: Peripheral, options: ConnectionOptions? = nil) async throws -> Peripheral.Connection
  {
    let ticket = try beginAttempt(to: peripheral, options: options)
    return try await Peripheral.Connection(peripheral, session: ticket.value)
  }

  func beginAttempt(to peripheral: Peripheral, options: ConnectionOptions? = nil) throws -> LinkStorage.Ticket {
    try Task.checkCancellation()
    return try admit(peripheral, options: options) {
      $0._connectionState.ticket()
    }
  }
}

extension LinkStorage {
  typealias Outcome = Result<Peripheral.Session, any Error>
  struct Ticket: Sendable {
    let result: Feed<Outcome?>

    var value: Peripheral.Session {
      get async throws {
        for await outcome in result.latestValues {
          guard let outcome else { continue }
          try Task.checkCancellation()
          return try outcome.get()
        }
        try Task.checkCancellation()
        throw CentralManager.RequestError.sessionUnavailable
      }
    }
  }

  // Called only on the shared Bluetooth executor inside admission. The reader
  // gets a cell for this attempt. Its only change is pending -> final result.
  func ticket() -> Ticket {
    if let session = feed.current.session {
      return Ticket(result: Writer<Outcome?>(.success(session)).feed)
    }
    if let pending { return Ticket(result: pending.result.feed) }
    let next = Pending()
    pending = next
    return Ticket(result: next.result.feed)
  }

  func settle(_ link: Peripheral.Link) {
    guard link.phase != .connecting, let cell = pending else { return }
    pending = nil
    switch link.phase {
    case .connected:
      guard let session = link.session else {
        cell.result.send(.failure(CentralManager.RequestError.sessionUnavailable))
        return
      }
      cell.result.send(.success(session))
    case .failedToConnect(let reason): cell.result.send(.failure(reason))
    case .disconnected(let reason): cell.result.send(.failure(reason ?? CBError(.notConnected)))
    case .disconnecting: cell.result.send(.failure(CBError(.operationCancelled)))
    case .connecting: break
    }
  }
}

extension ConnectionOptions {
  // Compare the requested flags, never an SDK object's live state. A start delay
  // only affects submission. It is already spent for an existing request.
  func checkJoin(existing: Self?) throws(CentralManager.RequestError) {
    guard startDelay == .zero else { throw .startDelayRequiresNewConnection }
    guard var existing else { throw .unknownConnectionOptions }
    existing.startDelay = .zero
    guard existing == self else { throw .conflictingConnectionOptions }
  }
}
