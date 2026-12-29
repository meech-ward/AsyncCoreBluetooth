internal import AsyncEvents
internal import AsyncObservable
import CoreBluetooth
import Foundation

/// One discovery callback. The data and signal strength belong to this report.
/// Keep the peripheral to share its live handle across discoveries.
public struct Advertisement: Sendable {
  /// The device that sent the advertisement. Keep it to connect later.
  public let peripheral: Peripheral
  /// The recognized fields in this particular report.
  public let advertisementData: [AdvertisementDataValue]
  /// Signal strength in dBm, or nil when Core Bluetooth supplied 127.
  public let rssi: Int?
}

/// A single-consumer sequence of reports from one scan.
/// Copies share the same reader and stop the same scan.
public struct AdvertisementScan: AsyncSequence, Sendable {
  fileprivate let reports: AsyncThrowingStream<Advertisement, any Error>
  fileprivate let stopAction: @BluetoothActor @Sendable () -> Void

  public func makeAsyncIterator() -> AsyncThrowingStream<Advertisement, any Error>.Iterator {
    reports.makeAsyncIterator()
  }

  /// Stops only this scan. Safe to call after another scan starts.
  /// Reports already buffered remain available to the iterator.
  @BluetoothActor public func stop() {
    stopAction()
  }
}

/// Discovers and connects to Bluetooth peripherals.
///
/// Keep one manager alive for as long as your app uses its devices. Pass it to
/// the screens that share those connections. Wait for `.poweredOn` before scanning.
///
/// ```swift
/// import AsyncCoreBluetooth
/// import CoreBluetooth
///
/// func listDevices(using manager: CentralManager) async throws {
///   for await state in (await manager.start()).latestValues {
///     if state == .unknown || state == .resetting { continue }
///     guard state == .poweredOn else { throw CentralManagerError.notPoweredOn }
///     for await device in try await manager.scanForPeripheralsStream(withServices: nil) {
///       print(device.identifier)
///     }
///     return
///   }
/// }
/// ```
@BluetoothActor public final class CentralManager {
  private let executor = BluetoothActor.shared.executor
  private let options: [String: Any]?
  private lazy var centralManagerDelegate: CentralManagerDelegate = {
    if options?[CBCentralManagerOptionRestoreIdentifierKey] != nil {
      return RestoringCentralManagerDelegate(centralManager: self)
    }
    return CentralManagerDelegate(centralManager: self)
  }()
  // A deinit on another executor can transfer the owner, without transferring an SDK object.
  @BluetoothActor private final class Radio { var manager: CBCentralManager? }
  private let radio = Radio()
  private var store = PeripheralStore()
  private var connections: [UUID: Peripheral] = [:]
  private var scan: Scan?
  private var pendingRestoredStop = false
  var restorationRequests: [RestorationKey: RestorationRequest] = [:]
  var hasStarted: Bool { radio.manager != nil }
  var hasRestorationIdentifier: Bool {
    guard let id = options?[CBCentralManagerOptionRestoreIdentifierKey] as? String else { return false }
    return !id.isEmpty
  }

  func cancelRestoration(_ key: RestorationKey, id: UUID) {
    if restorationRequests[key]?.id == id {
      restorationRequests[key] = nil
    }
    else if let device = connections[key.device] {
      device.notificationGroups[key.path]?.remove(id, on: device)
    }
  }

  // Only AsyncCoreBluetoothInterop exposes access to native objects.
  package var delegate: CBCentralManagerDelegate?

  package var centralManager: CBCentralManager {
    if let backend = radio.manager { return backend }
    let manager = CBCentralManager(delegate: centralManagerDelegate, queue: executor.queue, options: options)
    radio.manager = manager
    centralManagerDelegate.didInstallManager()
    return manager
  }

  private let _bleState = Writer<CBManagerState>(.unknown)
  private let _isScanning = ResettingWriter<Bool>(false) { $0 }
  private let _peripheralsScanned = ResettingWriter<[Peripheral]>([]) { !$0.isEmpty }
  private let _restoredState = ResettingWriter<CentralRestoredState?>(nil) { $0 != nil }

  /// Current Bluetooth availability, initially `.unknown`.
  public nonisolated let bleState: BluetoothState<CBManagerState>

  /// Whether a scan started or restored by this manager is active.
  public nonisolated let isScanning: BluetoothState<Bool>

  /// Unique devices in first-discovery order for a manual, restored or streaming peripheral scan.
  /// The list persists after stopping. Starting any scan clears it. Advertisement scans leave it empty.
  public nonisolated let peripheralsScanned: BluetoothState<[Peripheral]>

  /// The latest restoration snapshot. Remains available if restoration preceded subscription.
  /// Wait for `.poweredOn`, then rediscover services on restored connections before using their attributes.
  public nonisolated let restoredState: BluetoothState<CentralRestoredState?>

  /// Creates a manager without starting Bluetooth.
  public init(options: [String: Any]? = nil) {
    self.bleState = BluetoothState(_bleState.feed)
    self.isScanning = BluetoothState(_isScanning.feed)
    self.peripheralsScanned = BluetoothState(_peripheralsScanned.feed)
    self.restoredState = BluetoothState(_restoredState.feed)
    self.options = options
  }

  deinit {
    for request in restorationRequests.values { request.sink.finish(throwing: CancellationError()) }
    scan?.output.finish()
    let stopping = pendingRestoredStop
    let scanning = scan != nil || stopping
    Task { @BluetoothActor [radio, store, connections] in
      let backend = radio.manager
      if scanning, let backend, backend.state == .poweredOn { backend.stopScan() }
      for peripheral in store.unownedActive(excluding: connections) {
        peripheral.setConnectionState(.disconnected(CBError(.operationCancelled)))
      }
      for peripheral in connections.values {
        let source = peripheral.cbPeripheral
        if let backend, backend.state == .poweredOn, source.state == .connected || source.state == .connecting {
          backend.cancelPeripheralConnection(source)
        }
        peripheral.setConnectionState(.disconnected(CBError(.operationCancelled)))
      }
    }
  }

  /// Starts the manager once. Each call returns the same latest-state handle.
  /// Scanning and retrieving devices never start Bluetooth. Wait for `.poweredOn` first.
  @discardableResult
  public func start() -> BluetoothState<CBManagerState> {
    _ = centralManager
    return bleState
  }

  private let eventsWriter = EventSource<CentralEvent>(
    overflow: HistoryError.overflow,
    invalidCapacity: HistoryError.invalidCapacity
  )

  /// Follow future manager events in order. Subscribe before `start()` for startup events.
  ///
  /// A slow reader drains its buffer before throwing `HistoryError.overflow`.
  /// If more than 256 advertisements await processing, every active reader
  /// drains its buffer and throws `HistoryError.advertisementOverflow`.
  /// This ends an advertisement scan. Other scans and radio commands continue.
  /// Stopping a scan explicitly discards discoveries still awaiting processing.
  public func events(capacity: Int = 64) -> AsyncThrowingStream<CentralEvent, any Error> {
    eventsWriter.subscribe(capacity: capacity)
  }

  private func publish(_ event: CentralEvent) {
    eventsWriter.send(event)
  }

  // MARK: - Scanning

  private struct Scan {
    enum Output {
      case manual
      case peripherals(AsyncStream<Peripheral>.Continuation)
      case advertisements(AsyncThrowingStream<Advertisement, any Error>.Continuation)

      func finish(throwing error: (any Error)? = nil) {
        switch self {
        case .manual: break
        case .peripherals(let reader): reader.finish()
        case .advertisements(let reader): reader.finish(throwing: error)
        }
      }
    }

    let id: UUID
    let allowDuplicates: Bool
    let output: Output
    var seen: Set<UUID> = []
  }

  /// Starts a scan and streams each report with its payload and signal strength.
  ///
  /// This scan clears ``peripheralsScanned`` and leaves it empty. Keep the handles you need.
  /// Use one consumer. Request duplicates for sensors that change without connecting.
  /// The system controls which callbacks arrive. All delivered repeats count toward capacity.
  /// Ordinary iOS background scans require service IDs and ignore `allowDuplicates`.
  /// See <doc:Scanning> for the iOS 26 Live Activity exception.
  /// Call ``AdvertisementScan/stop()`` if you break early and keep the scan. Stopping lets the reader
  /// drain buffered reports. Cancelling a waiting iterator or releasing the stream and
  /// all its iterators requests cleanup of this scan only.
  ///
  /// A slow reader stops the scan and drains its accepted reports before throwing
  /// `HistoryError.overflow`. Loss in the delegate queue throws `HistoryError.advertisementOverflow`.
  /// Losing power ends the stream with `CentralManagerError.notPoweredOn`.
  /// - Throws: `HistoryError.invalidCapacity` for nonpositive capacity, `CancellationError`
  ///   for a cancelled task, or `CentralManagerError` if scanning is unavailable or already active.
  public func scanForAdvertisements(
    withServices services: [BluetoothUUID]? = nil,
    allowDuplicates: Bool = false,
    capacity: Int = 64
  ) throws -> AdvertisementScan {
    guard capacity > 0 else { throw HistoryError.invalidCapacity }
    try checkScanAvailability()
    let id = UUID()
    let options = [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
    let (stream, continuation) = AsyncThrowingStream<Advertisement, any Error>.makeStream(
      bufferingPolicy: .bufferingOldest(capacity)
    )
    let cancel = scanCancellation(for: id)
    continuation.onTermination = { reason in
      if case .cancelled = reason { cancel() }
    }
    beginScan(id: id, options: options, output: .advertisements(continuation))
    centralManager.scanForPeripherals(withServices: services?.map(\.native), options: options)
    return AdvertisementScan(reports: stream) { [weak self] in
      self?.stopScan(id: id)
    }
  }

  /// Starts a scan and returns a single-consumer stream. It keeps the newest 64
  /// pending discoveries. Use ``peripheralsScanned`` for the complete unique list.
  ///
  /// Cancellation while waiting for a result, or releasing the stream and its
  /// iterators, lets the next scan start immediately. If you keep the stream after leaving a loop,
  /// call ``stopScan()`` explicitly. Passing the allow-duplicates option yields
  /// repeated advertisements without duplicating the device in the list.
  /// - Throws: `CentralManagerError.notPoweredOn`, `CentralManagerError.alreadyScanning`,
  ///   or `CancellationError` if the task was already cancelled.
  public func scanForPeripheralsStream(
    withServices services: [BluetoothUUID]?,
    options: [String: Any]? = nil
  ) throws -> AsyncStream<Peripheral> {
    try checkScanAvailability()
    let id = UUID()
    let (stream, continuation) = AsyncStream<Peripheral>.makeStream(bufferingPolicy: .bufferingNewest(64))
    let cancel = scanCancellation(for: id)
    continuation.onTermination = { reason in
      if case .cancelled = reason { cancel() }
    }
    beginScan(id: id, options: options, output: .peripherals(continuation))
    centralManager.scanForPeripherals(withServices: services?.map(\.native), options: options)
    return stream
  }

  /// Starts a scan that continues until ``stopScan()`` or the radio becomes unavailable.
  public func scanForPeripherals(withServices services: [BluetoothUUID]?, options: [String: Any]? = nil) throws {
    try checkScanAvailability()
    beginScan(id: UUID(), options: options, output: .manual)
    centralManager.scanForPeripherals(withServices: services?.map(\.native), options: options)
  }

  /// Starts a manually stopped scan using Foundation UUIDs.
  public func scanForPeripherals(withServices services: [UUID], options: [String: Any]? = nil) throws {
    try scanForPeripherals(withServices: services.map { BluetoothUUID(CBUUID(nsuuid: $0)) }, options: options)
  }

  /// Starts a streaming scan using Foundation UUIDs.
  public func scanForPeripheralsStream(
    withServices services: [UUID],
    options: [String: Any]? = nil
  ) throws -> AsyncStream<Peripheral> {
    try scanForPeripheralsStream(withServices: services.map { BluetoothUUID(CBUUID(nsuuid: $0)) }, options: options)
  }

  // The backend can already report poweredOn while a previous loss is still
  // queued. Its cleanup would otherwise invalidate newly issued commands.
  private var backendIsReady: Bool {
    // Checking a precondition must not construct the native manager or close the restoration window.
    radio.manager?.state == .poweredOn && !centralManagerDelegate.hasPendingPowerLoss
  }

  var canIssueCommands: Bool {
    backendIsReady && self.bleState.current == .poweredOn
  }

  private func checkScanAvailability() throws {
    try Task.checkCancellation()
    guard canIssueCommands else { throw CentralManagerError.notPoweredOn }
    if let scan, !centralManagerDelegate.isActiveScan(scan.id) { stopScan(id: scan.id) }
    guard scan == nil, !centralManager.isScanning else { throw CentralManagerError.alreadyScanning }
  }

  // Invalidate the scan immediately, even if cancellation runs off the Bluetooth actor.
  // The queued stop checks the ID again so it cannot end a replacement scan.
  private func scanCancellation(for id: UUID) -> @Sendable () -> Void {
    { [weak self, weak centralManagerDelegate] in
      centralManagerDelegate?.abandonScan(id)
      Task { await self?.stopScan(id: id) }
    }
  }

  private func beginScan(id: UUID, options: [String: Any]?, output: Scan.Output) {
    let allowDuplicates = options?[CBCentralManagerScanOptionAllowDuplicatesKey] as? Bool ?? false
    scan = Scan(id: id, allowDuplicates: allowDuplicates, output: output)
    centralManagerDelegate.setScanID(id)
    _peripheralsScanned.send([])
    store.discardReleasedPeripherals()
    _isScanning.send(true)
  }

  /// Stops the active scan and finishes its stream. Safe to call repeatedly.
  /// Before the first power update, a restored scan stops delivering locally right away.
  /// The native stop waits for the radio to become ready.
  public func stopScan() {
    guard let scan else { return }
    stopScan(id: scan.id)
  }

  private func stopScan(id: UUID, throwing error: (any Error)? = nil) {
    guard scan?.id == id else { return }
    // Only a restored scan can be active before the first power update.
    if bleState.current == .unknown {
      pendingRestoredStop = true
    }
    else if backendIsReady {
      centralManager.stopScan()
    }
    finishScan(throwing: error)
  }

  private func recordPeripheral(_ peripheral: Peripheral) {
    // A recorder can run indefinitely. Only device scans keep a history of discoveries.
    if case .advertisements = scan?.output { return }
    let firstDiscovery = scan?.seen.insert(peripheral.identifier).inserted == true
    if firstDiscovery {
      _peripheralsScanned.send(peripheralsScanned.current + [peripheral])
    }
    if case .peripherals(let reader) = scan?.output, firstDiscovery || scan?.allowDuplicates == true {
      reader.yield(peripheral)
    }
  }

  private func finishScan(throwing error: (any Error)? = nil) {
    guard let scan else { return }
    self.scan = nil
    centralManagerDelegate.endScan(scan.id)
    _isScanning.send(false)
    scan.output.finish(throwing: error)
  }

  // MARK: - Connections

  /// A connection or disconnection request the manager could not accept.
  ///
  /// For `unknownDevice`, retrieve or rediscover the device with this manager.
  /// A Bluetooth reset can invalidate an old handle even if its identifier still matches.
  public enum RequestError: Error, Equatable {
    /// Check that this manager owns the handle and is powered on. Wait for a pending
    /// disconnect to finish. For `sessionUnavailable`, disconnect before reconnecting.
    case unknownDevice, notPoweredOn, disconnecting, sessionUnavailable
    /// No new request was made. Omit options only if the current configuration is acceptable.
    case conflictingConnectionOptions
    /// A restored or externally initiated connection has no recorded options.
    case unknownConnectionOptions
    /// A delay cannot be applied after a request starts.
    case startDelayRequiresNewConnection
    /// Use a nonnegative duration. Zero requests an immediate start.
    case negativeStartDelay
    /// A synchronous callback made a request while the manager was changing state.
    case transitionInProgress
  }

  /// Request a connection or join an existing one. Successful return says the
  /// request was accepted. A radio connection can still fail later.
  /// Omit options to accept the current configuration. Explicit options must
  /// match a known request. A positive start delay requires a new attempt.
  public func requestConnection(to peripheral: Peripheral, options: ConnectionOptions? = nil) throws(RequestError) {
    try admit(peripheral, options: options) { _ in }
  }

  // Both objects live on the Bluetooth actor. Keep the publication reentry check.
  // Admission and disconnection first verify this manager owns the exact handle.
  private func withLink<T: Sendable>(
    _ peripheral: Peripheral,
    _ action: @BluetoothActor (Peripheral) -> T
  ) throws(RequestError) -> T {
    guard !peripheral._connectionState.publishing else { throw .transitionInProgress }
    return action(peripheral)
  }

  func admit<T: Sendable>(
    _ peripheral: Peripheral,
    options: ConnectionOptions?,
    accepted: @BluetoothActor (Peripheral) -> T
  ) throws(RequestError) -> T {
    guard let source = store.source(for: peripheral) else { throw .unknownDevice }
    guard canIssueCommands else { throw .notPoweredOn }
    if let options, options.startDelay < .zero { throw .negativeStartDelay }
    if store.needsRefresh(peripheral) {
      // A client can keep a handle through power loss and retry without first
      // retrieving it again. Verify native identity before issuing a command.
      let known = centralManager.retrievePeripherals(withIdentifiers: [peripheral.identifier])
      guard let current = known.first(where: { $0.identifier == peripheral.identifier }), current === source else {
        throw .unknownDevice
      }
      _ = store.retrievedPeripheral(for: current, owner: self)
    }
    let link = peripheral.link.current
    switch link.phase {
    case .connecting, .connected:
      if link.phase == .connected {
        guard link.session != nil, peripheral.peripheralDelegate?.isAccepting == true else { throw .sessionUnavailable }
      }
      if let options { try options.checkJoin(existing: peripheral.requestedOptions) }
      return try withLink(peripheral, accepted)
    case .disconnecting: throw .disconnecting
    case .disconnected, .failedToConnect: break
    }
    let result = try withLink(peripheral) { device in
      device.requestedOptions = options ?? ConnectionOptions()
      device._connectionState.update(.connecting)
      return accepted(device)
    }
    connections[source.identifier] = peripheral
    store.beginConnection(to: peripheral, after: centralManagerDelegate.lastConnectionSequence)
    centralManager.connect(source, options: options?.native)
    return result
  }

  /// Ask the manager to end the connection or pending attempt for all its callers.
  /// Success means it accepted the request. Observe the device’s connection state for completion.
  public func requestDisconnection(from peripheral: Peripheral) throws(RequestError) {
    guard let source = store.source(for: peripheral) else { throw .unknownDevice }
    // Overflow may have stopped capture before the consumer gets its turn.
    // Retire only that adapter. Flushing a healthy one can start queued writes.
    if peripheral.peripheralDelegate?.overflowed == true { peripheral.flushCallbacks() }
    switch peripheral.link.current.phase {
    case .disconnected, .failedToConnect, .disconnecting: return
    case .connecting, .connected: break
    }
    guard canIssueCommands else { throw .notPoweredOn }
    // A final peripheral observer can re-enter while the link is still
    // publishing the previous session. A retired overflow adapter is nil
    // and must still allow an explicit disconnect.
    if peripheral.peripheralDelegate?.isAccepting == false { throw .transitionInProgress }
    try withLink(peripheral) { $0._connectionState.update(.disconnecting) }
    centralManager.cancelPeripheralConnection(source)
  }

  /// Asks for matching system connection events, delivered by ``events(capacity:)``.
  /// macOS lacks registration support.
  public func registerForConnectionEvents(
    options: [CBConnectionEventMatchingOption: Any]? = nil
  ) throws(CentralManagerError) {
    #if os(macOS)
      throw .connectionEventsUnavailable
    #else
      guard canIssueCommands else { throw .notPoweredOn }
      centralManager.registerForConnectionEvents(options: options)
    #endif
  }

  // MARK: - Retrieval and feature support

  /// Returns system-connected devices matching the services. Connect locally
  /// before using a device that was connected by another application.
  /// - Throws: `CentralManagerError.notPoweredOn` if Bluetooth is unavailable.
  public func retrieveConnectedPeripherals(
    withServices services: [BluetoothUUID]
  ) async throws(CentralManagerError)
    -> [Peripheral]
  {
    guard canIssueCommands else { throw .notPoweredOn }
    let sources = centralManager.retrieveConnectedPeripherals(withServices: services.map(\.native))
    return sources.map { store.retrievedPeripheral(for: $0, owner: self) }
  }

  /// Returns known devices. A live peripheral keeps its identity within this manager.
  /// After a power cycle a new native object can replace an idle handle. Use
  /// the newly returned handle and rediscover services for the new session.
  /// - Throws: `CentralManagerError.notPoweredOn` if Bluetooth is unavailable.
  public func retrievePeripherals(withIdentifiers identifiers: [UUID]) async throws(CentralManagerError) -> [Peripheral]
  {
    guard canIssueCommands else { throw .notPoweredOn }
    return centralManager.retrievePeripherals(withIdentifiers: identifiers).map {
      store.retrievedPeripheral(for: $0, owner: self)
    }
  }

  /// Returns nil when Core Bluetooth has no device matching the identifier.
  /// - Throws: `CentralManagerError.notPoweredOn` if Bluetooth is unavailable.
  public func retrievePeripheral(withIdentifier identifier: UUID) async throws(CentralManagerError) -> Peripheral? {
    try await retrievePeripherals(withIdentifiers: [identifier]).first
  }

  #if !os(macOS)
    /// Whether this platform supports the specified central features.
    public static func supports(_ features: CBCentralManager.Feature) -> Bool {
      CBCentralManager.supports(features)
    }
  #endif
}

// MARK: - Ordered delegate delivery

extension CentralManager {
  func receive(_ callback: CentralManagerDelegate.Callback) {
    let manager = centralManager
    switch callback {
    case .state(let state):
      updateState(state)
      if state != .poweredOn { centralManagerDelegate.didProcessPowerLoss() }
      publish(.stateChanged(state))
      delegate?.centralManagerDidUpdateState(manager)

    case .restore(let dictionary, let scanID):
      restore(dictionary, scanID: scanID)
      delegate?.centralManager?(manager, willRestoreState: dictionary)

    case .advertisementReaderFull(let id):
      stopScan(id: id)

    case .lostAdvertisements(let id):
      guard scan?.id == id, centralManagerDelegate.isActiveScan(id) else { return }
      eventsWriter.failSubscribers(throwing: HistoryError.advertisementOverflow)
      if case .advertisements = scan?.output {
        stopScan(id: id, throwing: HistoryError.advertisementOverflow)
      }

    case .discovery(let source, let name, let data, let rssi, let id):
      guard scan?.id == id, centralManagerDelegate.isActiveScan(id) else { return }
      let peripheral = store.peripheral(for: source, owner: self)
      // Discovery can supply a name before a peripheral delegate is installed.
      // A delayed callback from another SDK handle must not rename the current one.
      if peripheral.cbPeripheral === source, peripheral.name.current != name {
        peripheral._name.send(name)
      }
      recordPeripheral(peripheral)
      let signal = rssi.intValue == 127 ? nil : rssi.intValue
      // Decode once when both the current scan and manager observers want this report.
      lazy var values = data.compactMap { AdvertisementDataValue(key: $0.key, value: $0.value) }
      if !eventsWriter.subscriptions.isEmpty {
        publish(.discovered(peripheral: peripheral, advertisementData: values, rssi: signal))
      }
      if case .advertisements(let reader) = scan?.output {
        let report = Advertisement(peripheral: peripheral, advertisementData: values, rssi: signal)
        if case .dropped = reader.yield(report) {
          reader.finish(throwing: HistoryError.overflow)
          centralManagerDelegate.stopAfterPendingCallbacks(id)
        }
      }
      delegate?.centralManager?(manager, didDiscover: source, advertisementData: data, rssi: rssi)

    case .connected(let source, let sequence):
      if let peripheral = store.activePeripheral(for: source, sequence: sequence) {
        switch peripheral.link.current.phase {
        case .connecting:
          connections[source.identifier] = peripheral
          peripheral.setConnectionState(.connected)
          publish(.connected(peripheral))
        case .disconnecting where source.state == .connected:
          // A system retry won the race. Never publish it as a usable session.
          manager.cancelPeripheralConnection(source)
        default: break
        }
      }
      delegate?.centralManager?(manager, didConnect: source)

    case .failed(let source, let error, let sequence):
      if let peripheral = store.activePeripheral(for: source, sequence: sequence),
        peripheral.link.current.phase == .connecting || peripheral.link.current.phase == .disconnecting
      {
        connections[source.identifier] = nil
        let reason = error as? CBError ?? CBError(.unknown)
        peripheral.setConnectionState(.failedToConnect(reason))
        publish(.failedToConnect(peripheral: peripheral, error: reason))
      }
      delegate?.centralManager?(manager, didFailToConnect: source, error: error)

    case .disconnected(let source, let timestamp, let isReconnecting, let error, let sequence):
      if let peripheral = store.activePeripheral(for: source, sequence: sequence) {
        let reason = error.map { $0 as? CBError ?? CBError(.unknown) }
        let cancelling = peripheral.link.current.phase == .disconnecting
        if isReconnecting && cancelling && manager.state == .poweredOn {
          // The original link is gone. The system's reconnect is still in flight.
          // Keep the device and the admission barrier until its terminal callback.
          peripheral.finishDisconnectedSession(packetError: nil)
          cancelSystemReconnect(of: peripheral, sequence: sequence)
        }
        else {
          let resume = isReconnecting && !cancelling
          connections[source.identifier] = resume ? peripheral : nil
          peripheral.setConnectionState(.disconnected(reason), reconnecting: resume)
          publish(.disconnected(peripheral: peripheral, timestamp: timestamp, isReconnecting: resume, error: reason))
        }
      }
      // Prefer the detailed callback. Forward once to a legacy-only observer.
      if delegate?.centralManager?(
        manager,
        didDisconnectPeripheral: source,
        timestamp: timestamp,
        isReconnecting: isReconnecting,
        error: error
      ) == nil {
        delegate?.centralManager?(manager, didDisconnectPeripheral: source, error: error)
      }

    #if !os(macOS)
      case .connection(let event, let source):
        let peripheral = store.peripheral(for: source, owner: self)
        publish(.connection(event, peripheral: peripheral))
        delegate?.centralManager?(manager, connectionEventDidOccur: event, for: source)

      case .authorization(let source, let authorized):
        let peripheral = store.peripheral(for: source, owner: self)
        publish(.ancsAuthorizationChanged(peripheral: peripheral, authorized: authorized))
        delegate?.centralManager?(manager, didUpdateANCSAuthorizationFor: source)
    #endif
    }
  }

  // The system may start reconnecting only after the disconnect callback returns.
  // A terminal callback or a new attempt must make deferred cancellation a no-op.
  private func cancelSystemReconnect(of peripheral: Peripheral, sequence: UInt64) {
    let source = peripheral.cbPeripheral
    if source.state == .disconnected {
      Task { @BluetoothActor [weak self, weak peripheral] in
        guard let self, let peripheral, canIssueCommands,
          peripheral.link.current.phase == .disconnecting,
          store.activePeripheral(for: peripheral.cbPeripheral, sequence: sequence) === peripheral,
          peripheral.cbPeripheral.state != .disconnecting
        else { return }
        centralManager.cancelPeripheralConnection(peripheral.cbPeripheral)
      }
    }
    else if source.state != .disconnecting {
      centralManager.cancelPeripheralConnection(source)
    }
  }

  private func updateState(_ state: CBManagerState) {
    // A restore, if any, precedes the first state callback.
    if !restorationRequests.isEmpty { resolveRestoration([]) }
    if pendingRestoredStop {
      pendingRestoredStop = false
      // A loss of power ends the restored scan. Never carry this stop into another scan.
      if state == .poweredOn, backendIsReady, scan == nil, centralManager.isScanning {
        centralManager.stopScan()
      }
    }
    if state != .poweredOn {
      finishScan(throwing: CentralManagerError.notPoweredOn)
      let active = Array(connections.values) + store.unownedActive(excluding: connections)
      connections.removeAll()
      if state == .poweredOff {
        store.didPowerOff()
      }
      else {
        store = PeripheralStore()
        _peripheralsScanned.send([])
      }
      for peripheral in active {
        peripheral.setConnectionState(.disconnected(CBError(.notConnected)))
      }
    }
    _bleState.send(state)
    if state == .poweredOn, canIssueCommands {
      for peripheral in connections.values {
        peripheral._connectionState.finishRestoration()
        peripheral.notificationsChangedConnection()
      }
    }
  }

  private func restore(_ dictionary: [String: Any], scanID: UUID?) {
    let sources = dictionary[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    let peripherals = sources.map { source in
      let peripheral = store.peripheral(for: source, owner: self)
      if source.state != .disconnected { connections[source.identifier] = peripheral }
      return peripheral
    }
    let options = dictionary[CBCentralManagerRestoredStateScanOptionsKey] as? [String: Any]
    let snapshot = CentralRestoredState(
      peripherals: peripherals,
      scanServices: (dictionary[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID])?.map(BluetoothUUID.init),
      allowDuplicates: options?[CBCentralManagerScanOptionAllowDuplicatesKey] as? Bool ?? false,
      solicitedServiceUUIDs: (options?[CBCentralManagerScanOptionSolicitedServiceUUIDsKey] as? [CBUUID])?.map(
        BluetoothUUID.init
      ),
      isScanning: scanID != nil
    )
    if let scanID { beginScan(id: scanID, options: options, output: .manual) }
    resolveRestoration(peripherals)
    _restoredState.send(snapshot)
    publish(.restored(snapshot))
  }
}

extension CentralManager {
  // Block submission at capture, without discarding prior acknowledgements.
  func stopCommandsIfNeeded(for callback: CentralManagerDelegate.Callback) {
    switch callback {
    case .disconnected(let source, _, _, _, let sequence):
      store.activePeripheral(for: source, sequence: sequence)?.peripheralDelegate?.stopAccepting()
    case .state(let state) where state != .poweredOn:
      for device in Array(connections.values) + store.unownedActive(excluding: connections) {
        device.peripheralDelegate?.stopAccepting()
      }
    default: break
    }
  }
}
