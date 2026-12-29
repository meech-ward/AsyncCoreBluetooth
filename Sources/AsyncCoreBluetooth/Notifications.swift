import CoreBluetooth
import Foundation

extension Peripheral {
  public enum NotificationError: Error, Equatable {
    case ambiguousService, ambiguousCharacteristic
    case alreadyNotifying, managedByReader
    /// An enable completed without a Core Bluetooth error but reported notifications off.
    case enableRejected
    /// A disable completed without a Core Bluetooth error but reported notifications on.
    case disableRejected
    case stopped
  }

  /// Follow a characteristic on this device's existing or pending connection.
  /// Use connect first to await the original attempt and its error. Joining an idle
  /// device throws notConnected. After a drop, only a system reconnect resumes delivery.
  ///
  /// A clean requested disconnect ends the loop. An unexpected final drop
  /// throws the reported error or PeripheralConnectionError.disconnectedWhileWorking.
  /// Each loop starts listening on its first next() and has its own bounded buffer.
  /// Readers of the same unique service and characteristic share one subscription.
  /// Leaving a loop removes its reader. The last reader requests a disable only
  /// if the library enabled notifications on this connection. It never disconnects.
  /// A cancelled task gets CancellationError when it asks for the next packet,
  /// even if a packet is buffered, or if cancellation interrupts the wait.
  /// Accepted packets drain in order before an upstream error. A full reader throws
  /// Characteristic.PacketError.overflow. Gaps are possible. Nothing is replayed.
  /// A switch already on at discovery is observed passively. Stopping the loop
  /// leaves it on. A manual enable before the first attachment remains exclusive.
  /// An attached group keeps its place while it rediscovers a unique replacement
  /// after a service change or system reconnect.
  /// Use explicit discovery and setNotifyValue for duplicate IDs or when a write
  /// needs a confirmed listener first. Creating this sequence doesn't register one.
  /// A failed final disable can outlive the loop. A new reader receives that failure
  /// if the characteristic is still enabled. Use setNotifyValue to take manual control.
  public nonisolated func notifications(
    for characteristic: BluetoothUUID,
    in service: BluetoothUUID,
    capacity: Int = 64
  ) -> some AsyncSequence<Data, any Error> & Sendable {
    NotificationSequence(device: self, path: .init(service: service, field: characteristic), capacity: capacity)
  }
}

struct NotificationPath: Hashable, Sendable {
  let service: BluetoothUUID
  let field: BluetoothUUID
}

private typealias Packets = AsyncThrowingStream<Data, any Error>

// Keeping the sequence alive after a loop must not keep the switch on.
struct NotificationSequence: AsyncSequence, Sendable {
  typealias Element = Data
  let device: Peripheral
  let path: NotificationPath
  let capacity: Int

  func makeAsyncIterator() -> Iterator { Iterator(source: self) }

  struct Iterator: AsyncIteratorProtocol {
    private let source: NotificationSequence?
    private var reader: Packets.Iterator?
    private var finished = false

    init(source: NotificationSequence) { self.source = source }

    // Both paths check cancellation before draining queued values and after a wait.
    init(stream: AsyncThrowingStream<Data, any Error>) {
      source = nil
      reader = stream.makeAsyncIterator()
    }

    mutating func next() async throws -> Data? {
      try await next(isolation: #isolation)
    }

    mutating func next(isolation actor: isolated (any Actor)?) async throws -> Data? {
      guard !finished else { return nil }
      do {
        try Task.checkCancellation()
        if reader == nil, let source {
          let stream = try await source.device.listen(to: source.path, capacity: source.capacity)
          reader = stream.makeAsyncIterator()
        }
        let result = try await reader?.next(isolation: actor)
        try Task.checkCancellation()
        if result == nil { finished = true }
        return result
      }
      catch {
        finished = true
        reader = nil
        throw error
      }
    }
  }
}

extension Peripheral {
  fileprivate func listen(to path: NotificationPath, capacity: Int) throws -> Packets {
    try Task.checkCancellation()
    guard capacity > 0 else { throw Characteristic.PacketError.invalidCapacity }
    // A just-captured packet or stop belongs to the existing audience.
    flushCallbacks()
    guard !overflowed else { throw PeripheralOperationError.callbackOverflow }
    switch connectionState.current {
    case .connecting, .connected, .restoring: break
    default: throw PeripheralOperationError.notConnected
    }
    let group = notificationGroups[path] ?? NotificationGroup(path)
    notificationGroups[path] = group
    return group.join(on: self, capacity: capacity)
  }

  // Called after the disconnect and system-reconnect decision in the same actor turn.
  // A later explicit connect must not revive subscriptions from a terminal disconnect.
  func notificationsChangedConnection(disconnectError: (any Error)? = nil) {
    switch connectionState.current {
    case .disconnected(let error): endNotifications(disconnectError ?? error)
    case .failedToConnect(let error): endNotifications(error)
    case .unavailable: endNotifications(PeripheralOperationError.notConnected)
    default:
      for group in notificationGroups.values { group.refresh(on: self) }
    }
  }

  func endNotifications(_ error: (any Error)?) {
    let groups = notificationGroups.values
    notificationGroups.removeAll()
    for group in groups { group.end(error) }
  }
}

// Exactly one group per device and UUID pair. No task per packet or per reader.
// Only the Bluetooth actor mutates demand, binds an instance or changes the switch.
@BluetoothActor final class NotificationGroup {
  private let path: NotificationPath
  private var readers: [UUID: Packets.Continuation] = [:]
  private var pending: PendingRestoration?
  private var field: Characteristic?
  private var hasAttached = false
  private var closing = false
  private var busy = false

  init(_ path: NotificationPath) { self.path = path }

  func attach(_ target: Characteristic) {
    field = target
    hasAttached = true
    target.notificationGroup = self
  }

  // The replacement becomes visible before the worker can attach to it.
  // A service change can replace a handle even when the session stays the same.
  func isRecovering(_ service: Service, in services: [Service]) -> Bool {
    hasAttached && field?.isValid != true && ambiguity(of: service, in: services) == nil
  }

  // Only a unique top-level path belongs to managed discovery. A concurrent
  // discovery can add another instance while we await the characteristics.
  private func ambiguity(of service: Service, in services: [Service]) -> Peripheral.NotificationError? {
    let matches = services.filter { $0.uuid == path.service }
    guard matches.count == 1, matches.first === service else { return .ambiguousService }
    guard service.currentCharacteristics.count(where: { $0.uuid == path.field }) == 1 else {
      return .ambiguousCharacteristic
    }
    return nil
  }

  fileprivate func join(on device: Peripheral, capacity: Int) -> Packets {
    let (stream, sink) = Packets.makeStream(bufferingPolicy: .bufferingOldest(capacity))
    let id = UUID()
    // A reader can replace the last one before the disable task gets a turn.
    if readers.isEmpty, !closing, field?.isValid == true { hasAttached = true }
    readers[id] = sink
    sink.onTermination = { [weak self, weak device] _ in
      Task { @BluetoothActor in
        guard let device else { return }
        self?.remove(id, on: device)
      }
    }
    refresh(on: device)
    return stream
  }

  func accept(_ result: Result<Data, any Error>, on device: Peripheral) {
    guard !closing else { return }
    switch result {
    case .success(let bytes):
      for sink in readers.values {
        if case .dropped = sink.yield(bytes) { sink.finish(throwing: Characteristic.PacketError.overflow) }
      }
    case .failure(let error): fail(error, on: device)
    }
  }

  private func finishReaders(_ error: (any Error)?) {
    hasAttached = false
    pending = nil
    let sinks = readers.values
    readers.removeAll()
    for sink in sinks { sink.finish(throwing: error) }
  }

  func unexpectedChange(_ error: (any Error)?, on device: Peripheral) {
    // A valid handle can be silent. Release it before another reader can join.
    if field?.notifying == false { releaseField() }
    fail(error ?? Peripheral.NotificationError.stopped, on: device)
  }

  private func fail(_ error: any Error, on device: Peripheral) {
    finishReaders(error)
    refresh(on: device)
  }

  private func releaseField() {
    closing = false
    field?.notificationGroup = nil
    field = nil
  }

  func end(_ error: (any Error)?) {
    releaseField()
    finishReaders(error)
  }

  func recoverIfInvalidated(on device: Peripheral) {
    if field?.isValid == false { refresh(on: device) }
  }

  // One finite task during setup or teardown. Cancellation of any one reader
  // cannot abandon an outstanding enable or disable. Inspect demand after each step.
  func refresh(on device: Peripheral) {
    guard !busy else { return }
    if field?.isValid == false || (readers.isEmpty && field?.inheritedNotifications == true) {
      releaseField()
    }
    if readers.isEmpty && field == nil {
      if device.notificationGroups[path] === self { device.notificationGroups[path] = nil }
      return
    }
    let needsEnable = !readers.isEmpty && field == nil
    let needsDisable = readers.isEmpty && field != nil
    guard needsEnable || needsDisable,
      case .connected(let link) = device.connectionState.current,
      device.peripheralDelegate?.canIssueCommands == true
    else { return }
    busy = true
    Task { @BluetoothActor in
      defer {
        busy = false
        if device.notificationGroups[path] === self { refresh(on: device) }
      }
      guard canWork(on: link) else { return }
      if let field {
        if readers.isEmpty { await disable(field, using: link) }
      }
      else {
        await start(using: link)
      }
    }
  }

  private func canWork(on link: Peripheral.Connection) -> Bool {
    link.peripheral.notificationGroups[path] === self && link.isCurrent
      && link.peripheral.peripheralDelegate?.canIssueCommands == true
  }

  private func start(using link: Peripheral.Connection) async {
    // Each fresh setup gets one rediscovery if its service changes mid-request.
    // Finishing the previous reader's disable cannot consume this retry.
    for attempt in 0...1 {
      guard !readers.isEmpty else { return }
      let result = await Result { try await enable(using: link) }
      guard case .failure(let error) = result, canWork(on: link) else { return }
      if let field, field.notifying {
        // The enable failed but the switch is on. Keep this worker in charge
        // through cleanup so the next reader cannot adopt that failed setup.
        finishReaders(error)
        await disable(field, using: link)
        return
      }
      releaseField()
      if attempt == 0, error as? PeripheralOperationError == .invalidated { continue }
      finishReaders(error)
      return
    }
  }

  private func enable(using link: Peripheral.Connection) async throws {
    let services = try await link.discoverServices([path.service])
    guard !readers.isEmpty else { return }
    guard let service = services.first else { throw ServiceError.unableToFindServices }
    guard services.count == 1 else { throw Peripheral.NotificationError.ambiguousService }
    let fields = try await link.discoverCharacteristics([path.field], for: service)
    guard !readers.isEmpty else { return }
    guard let target = fields.first else { throw CharacteristicError.unableToFindCharacteristics }
    try link.validate(target)
    if let error = ambiguity(of: service, in: link.peripheral.services.current ?? []) { throw error }
    guard !link.peripheral.notificationChanges.hasPending(for: target.characteristic) else {
      throw PeripheralOperationError.notificationChangeInProgress
    }
    guard !link.peripheral.reads.hasPending(for: target.characteristic) else {
      throw PeripheralOperationError.readInProgress
    }
    if let failure = target.notificationFailure { throw failure }
    if target.notifying && !target.inheritedNotifications {
      throw Peripheral.NotificationError.alreadyNotifying
    }
    adopt(target, on: link.peripheral)
    guard !readers.isEmpty else { return }
    // Attach before enabling. An early packet may precede the state callback.
    attach(target)
    if target.inheritedNotifications { return }
    guard try await link.changeNotifications(true, for: target, owner: self) else {
      throw Peripheral.NotificationError.enableRejected
    }
  }

  private func disable(_ target: Characteristic, using link: Peripheral.Connection) async {
    closing = true
    defer { releaseField() }
    let outcome = await Result {
      guard try await !link.changeNotifications(false, for: target, owner: self) else {
        throw Peripheral.NotificationError.disableRejected
      }
    }
    // The original reader has left. A confirmed off or retired switch no
    // longer conflicts with new demand, even if its callback carried an error.
    guard case .failure(let error) = outcome, canWork(on: link), target.isValid, target.notifying else { return }
    finishReaders(error)
  }
}

// The buffer is local to one requested path. Keep the original native identity
// until discovery proves the path is unique and the same switch is still on.
@BluetoothActor private final class PendingRestoration {
  let request: RestorationRequest
  var source: CBCharacteristic?
  var packets: [Data] = []

  init(request: RestorationRequest) { self.request = request }
}

extension NotificationGroup {
  func reserve(_ request: RestorationRequest) {
    pending = PendingRestoration(request: request)
    readers[request.id] = request.sink
  }

  func remove(_ id: UUID, on device: Peripheral) {
    guard readers.removeValue(forKey: id) != nil else { return }
    if pending?.request.id == id { pending = nil }
    if readers.isEmpty { hasAttached = false }
    refresh(on: device)
  }

  func rejectPending(_ error: any Error, on device: Peripheral) {
    guard let request = pending?.request else { return }
    remove(request.id, on: device)
    request.sink.finish(throwing: error)
  }

  func stage(_ value: Result<Data, any Error>, from raw: CBCharacteristic, on device: Peripheral) {
    guard let pending else { return }
    if let previous = pending.source, previous !== raw {
      return rejectPending(Peripheral.NotificationError.ambiguousCharacteristic, on: device)
    }
    switch value {
    case .failure(let error):
      rejectPending(error, on: device)
    case .success(let bytes):
      guard pending.packets.count < pending.request.capacity else {
        return rejectPending(Characteristic.PacketError.overflow, on: device)
      }
      pending.source = raw
      pending.packets.append(bytes)
    }
  }

  private func adopt(_ target: Characteristic, on device: Peripheral) {
    guard let startup = pending else { return }
    guard target.inheritedNotifications && target.notifying else {
      return rejectPending(CentralManager.RestorationError.notRestored, on: device)
    }
    if let source = startup.source, source !== target.characteristic {
      return rejectPending(PeripheralOperationError.invalidated, on: device)
    }
    pending = nil
    for bytes in startup.packets {
      if case .terminated = startup.request.sink.yield(bytes) {
        return remove(startup.request.id, on: device)
      }
    }
  }
}
