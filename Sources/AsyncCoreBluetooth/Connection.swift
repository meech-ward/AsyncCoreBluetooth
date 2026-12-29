extension Peripheral {
  /// Commands tied to one successful connection. A reconnect creates a new identity.
  /// Keep the central manager alive. Dropping this value does not disconnect the device.
  public struct Connection: Sendable, Hashable {
    /// The device for this session. It can outlive the connection.
    public let peripheral: Peripheral
    /// The identity of this connection. A reconnect creates a different session.
    public let session: Session

    init(_ peripheral: Peripheral, session: Session) {
      self.peripheral = peripheral
      self.session = session
    }

    /// A snapshot for deciding whether a delayed result still belongs to this connection.
    /// Each command checks the session again at registration.
    public var isCurrent: Bool { peripheral.link.current.session == session }
  }
}

@BluetoothActor
extension Peripheral.Connection {
  func validateSession() throws {
    try peripheral.requireConnected()
    guard isCurrent else { throw PeripheralOperationError.invalidated }
  }

  func perform<Value: Sendable>(
    _ queue: PeripheralOperationQueue<Value>,
    for target: AnyObject,
    start: @escaping @BluetoothActor (Peripheral) -> Void
  ) async throws -> Value {
    try await peripheral.perform(queue, for: target, checking: session, start: start)
  }
}
