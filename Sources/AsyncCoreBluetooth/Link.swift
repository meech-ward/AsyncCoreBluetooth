internal import AsyncEvents
internal import AsyncObservable

extension Peripheral {
  /// One observation of the link and permission to try session-bound work.
  /// Commands recheck the token. A connected radio may have no usable session.
  struct Link: Sendable, Equatable {
    let phase: PeripheralConnectionPhase
    private let identity: Session?
    let isRestoring: Bool

    var session: Session? { isRestoring ? nil : identity }

    init(phase: PeripheralConnectionPhase, session: Session?, restoring: Bool = false) {
      self.phase = phase
      identity = phase == .connected ? session : nil
      isRestoring = restoring && identity != nil
    }

    var ready: Self { Self(phase: phase, session: identity) }
  }
}

/// Private to one Peripheral actor. No mutex is necessary for publishing,
/// joining or settling one attempt.
final class LinkStorage {
  final class Pending {
    let result = Writer<Outcome?>(nil)
  }

  var pending: Pending?
  private let source: Writer<Peripheral.Link>
  private let history = EventSource<PeripheralConnectionPhase>(
    overflow: HistoryError.overflow,
    invalidCapacity: HistoryError.invalidCapacity
  )
  private(set) var publishing = false

  init(_ phase: PeripheralConnectionPhase, session: Peripheral.Session?, restoring: Bool = false) {
    source = Writer(Peripheral.Link(phase: phase, session: session, restoring: restoring))
  }

  deinit { retireSession() }

  var current: PeripheralConnectionPhase { source.feed.current.phase }
  var feed: Feed<Peripheral.Link> { source.feed }

  func transitions(capacity: Int) -> AsyncThrowingStream<PeripheralConnectionPhase, any Error> {
    history.subscribe(capacity: capacity, initial: current)
  }

  func update(
    _ phase: PeripheralConnectionPhase,
    session: Peripheral.Session? = nil,
    restoring: Bool = false,
    reconnecting: Bool = false
  ) {
    let outer = publishing
    publishing = true
    defer { publishing = outer }
    // A system retry is already in progress when the disconnect arrives.
    // Another actor can read between any two sends, even in one Bluetooth actor turn.
    let link = Peripheral.Link(phase: reconnecting ? .connecting : phase, session: session, restoring: restoring)
    source.send(link)
    if !link.isRestoring { settle(link) }
    history.send(phase)
    if reconnecting { history.send(.connecting) }
  }

  // The SDK reported the radio connection earlier. Make its session usable
  // without inventing a second connected event in the phase history.
  func finishRestoration() {
    let prior = source.feed.current
    guard prior.isRestoring else { return }
    let outer = publishing
    publishing = true
    defer { publishing = outer }
    let link = prior.ready
    source.send(link)
    settle(link)
  }

  func retireSession() {
    let prior = source.feed.current
    if prior.isRestoring || prior.session != nil {
      let outer = publishing
      publishing = true
      defer { publishing = outer }
      source.send(.init(phase: prior.phase, session: nil))
    }
  }
}
