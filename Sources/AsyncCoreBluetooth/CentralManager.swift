import AsyncObservable
@preconcurrency import CoreBluetooth
@preconcurrency import CoreBluetoothMock
import Foundation

/// Discovers and connects to Bluetooth peripherals. Keep this actor alive for the
/// duration of your Bluetooth work. Wait for `.poweredOn` before sending commands.
///
/// ```swift
/// import AsyncCoreBluetooth
/// import AsyncObservable
/// import CoreBluetooth
/// import CoreBluetoothMock
///
/// @MainActor
/// func findMonitors(using manager: CentralManager) async throws {
///   let state = await manager.start().first { @Sendable in
///     $0 != .unknown && $0 != .resetting
///   }
///   try Task.checkCancellation()
///   guard state == .poweredOn else { throw CentralManagerError.notPoweredOn }
///
///   let service = CBUUID(string: "180D")
///   let devices = try await manager.scanForPeripheralsStream(withServices: [service])
///   for await device in devices {
///     print(device.identifier)
///   }
///   try Task.checkCancellation()
/// }
/// ```
public actor CentralManager {
  private let forceMock: Bool
  private let executor: BluetoothExecutor
  private let options: [String: Any]?
  private lazy var centralManagerDelegate = CentralManagerDelegate(centralManager: self)
  private var backend: CBMCentralManager?
  private var store = PeripheralStore()
  private var connections: [UUID: Peripheral] = [:]
  private var scan: Scan?

  // CBM's native adapter reads and changes its peripheral cache both from
  // callbacks and from commands. Use one serial queue for both.
  /// The serial executor shared by this manager and its peripherals.
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    executor.asUnownedSerialExecutor()
  }

  /// The optional legacy delegate receives the original callback payloads on the manager's queue.
  public var delegate: CBMCentralManagerDelegate?

  /// The underlying manager. Replacing its delegate bypasses async delivery.
  public var centralManager: CBMCentralManager {
    get {
      if let backend { return backend }
      let manager = CBMCentralManagerFactory.instance(
        delegate: centralManagerDelegate,
        queue: executor.queue,
        options: options,
        forceMock: forceMock
      )
      backend = manager
      return manager
    }
    set { backend = newValue }
  }

  private let _bleState = BluetoothState<CBMManagerState>(.unknown)
  private let _isScanning = BluetoothState(false)
  private let _peripheralsScanned = BluetoothState<[Peripheral]>([])

  /// Current Bluetooth availability, initially `.unknown`.
  @MainActor
  public var bleState: some AsyncObservableReadOnly<CBMManagerState> { _bleState }

  /// Whether a scan started or restored by this manager is active.
  @MainActor
  public var isScanning: some AsyncObservableReadOnly<Bool> { _isScanning }

  /// Unique devices in first-discovery order. Starting another scan clears this list.
  @MainActor
  public var peripheralsScanned: some AsyncObservableReadOnly<[Peripheral]> { _peripheralsScanned }

  /// Creates a manager without starting Bluetooth.
  /// - Parameters:
  ///   - delegate: Optional legacy delegate for CoreBluetoothMock callbacks.
  ///   - queue: Optional target queue. Native Bluetooth uses a private serial queue
  ///     by default. The mock defaults to the main queue to share its advertising timers.
  ///   - options: Manager initialization options, including an optional restoration identifier.
  ///     Capture restored identifiers in the delegate's `willRestoreState` callback.
  ///     After `.poweredOn`, retrieve them through this manager and rediscover their services.
  ///   - forceMock: Use the simulated backend even on physical devices.
  public init(
    delegate: CBMCentralManagerDelegate? = nil,
    queue: DispatchQueue? = nil,
    options: [String: Any]? = nil,
    forceMock: Bool = false
  ) {
    self.delegate = delegate
    // The factory always uses the mock on simulators. Its advertising timers
    // access the mock's peripheral map directly from the main run loop.
    #if targetEnvironment(simulator)
      let usesMock = true
    #else
      let usesMock = forceMock
    #endif
    let target = queue ?? (usesMock ? DispatchQueue.main : nil)
    self.executor = BluetoothExecutor(label: "AsyncCoreBluetooth.CentralManager", target: target)
    self.options = options
    self.forceMock = usesMock
  }

  deinit {
    if !_peripheralsScanned.current.isEmpty { _peripheralsScanned.update([]) }
    if let scan {
      scan.continuation?.finish()
      _isScanning.update(false)
      if let backend {
        executor.queue.async {
          if backend.state == .poweredOn { backend.stopScan() }
        }
      }
    }
    let active = Array(connections.values)
    if let backend, !active.isEmpty {
      Task {
        for peripheral in active {
          await peripheral.withCBPeripheral { source in
            if backend.state == .poweredOn, source.state == .connected || source.state == .connecting {
              backend.cancelPeripheralConnection(source)
            }
          }
          await peripheral.setConnectionState(.disconnected(CBMError(.operationCancelled)))
        }
      }
    }
  }

  /// Starts the manager once. Each call returns an independent subscription
  /// with the current state followed by subsequent delegate updates.
  @discardableResult
  public func start() -> StreamOf<CBMManagerState> {
    _ = centralManager
    return _bleState.stream
  }

  // MARK: - Scanning

  private struct Scan {
    let id: UUID
    let allowDuplicates: Bool
    let continuation: AsyncStream<Peripheral>.Continuation?
    var seen: Set<UUID> = []
  }

  /// Starts a scan and returns a single-consumer stream. It keeps the newest 64
  /// pending discoveries. Use ``peripheralsScanned`` for the unique devices processed.
  /// At most 256 advertisements can wait for processing. Further advertisements
  /// are ignored until space becomes available. Stopping a scan frees its slots.
  ///
  /// Cancellation while waiting for a result, or releasing the stream and its
  /// iterators, lets the next scan start immediately. If you keep the stream after leaving a loop,
  /// call ``stopScan()`` explicitly. In the foreground, enabling duplicates can
  /// report a device repeatedly. It still appears only once in the list.
  /// - Throws: `CentralManagerError.notPoweredOn`, `CentralManagerError.alreadyScanning`,
  ///   or `CancellationError` if the task was already cancelled.
  public func scanForPeripheralsStream(withServices services: [CBUUID]?, options: [String: Any]? = nil) throws -> AsyncStream<Peripheral> {
    try checkScanAvailability()
    let id = UUID()
    let (stream, continuation) = AsyncStream<Peripheral>.makeStream(bufferingPolicy: .bufferingNewest(64))
    continuation.onTermination = { [weak self, weak centralManagerDelegate] reason in
      guard case .cancelled = reason else { return }
      centralManagerDelegate?.endScan(id)
      Task { await self?.stopScan(id: id) }
    }
    beginScan(id: id, options: options, continuation: continuation)
    centralManager.scanForPeripherals(withServices: services, options: options)
    return stream
  }

  /// Starts a scan that continues until ``stopScan()`` or the radio becomes unavailable.
  public func scanForPeripherals(withServices services: [CBUUID]?, options: [String: Any]? = nil) throws {
    try checkScanAvailability()
    beginScan(id: UUID(), options: options, continuation: nil)
    centralManager.scanForPeripherals(withServices: services, options: options)
  }

  /// Starts a manually stopped scan using Foundation UUIDs.
  public func scanForPeripherals(withServices services: [UUID], options: [String: Any]? = nil) throws {
    try scanForPeripherals(withServices: services.map(CBUUID.init(nsuuid:)), options: options)
  }

  /// Starts a streaming scan using Foundation UUIDs.
  public func scanForPeripheralsStream(withServices services: [UUID], options: [String: Any]? = nil) throws -> AsyncStream<Peripheral> {
    try scanForPeripheralsStream(withServices: services.map(CBUUID.init(nsuuid:)), options: options)
  }

  // The backend can already report poweredOn while a previous loss is still
  // queued. Its cleanup would otherwise invalidate newly issued commands.
  private var backendIsReady: Bool {
    centralManager.state == .poweredOn && !centralManagerDelegate.hasPendingPowerLoss
  }

  private var canIssueCommands: Bool {
    backendIsReady && _bleState.current == .poweredOn
  }

  private func checkScanAvailability() throws {
    try Task.checkCancellation()
    guard canIssueCommands else { throw CentralManagerError.notPoweredOn }
    if let scan, !centralManagerDelegate.isActiveScan(scan.id) { stopScan(id: scan.id) }
    guard scan == nil, !centralManager.isScanning else { throw CentralManagerError.alreadyScanning }
  }

  private func beginScan(id: UUID, options: [String: Any]?, continuation: AsyncStream<Peripheral>.Continuation?) {
    let allowDuplicates = options?[CBMCentralManagerScanOptionAllowDuplicatesKey] as? Bool ?? false
    scan = Scan(id: id, allowDuplicates: allowDuplicates, continuation: continuation)
    centralManagerDelegate.setScanID(id)
    _peripheralsScanned.update([])
    store.discardReleasedPeripherals()
    _isScanning.update(true)
  }

  /// Stops the active scan and finishes its stream. Safe to call repeatedly.
  public func stopScan() {
    guard let scan else { return }
    stopScan(id: scan.id)
  }

  private func stopScan(id: UUID) {
    guard scan?.id == id else { return }
    if centralManager.state == .poweredOn { centralManager.stopScan() }
    finishScan()
  }

  private func finishScan() {
    guard let scan else { return }
    self.scan = nil
    centralManagerDelegate.endScan(scan.id)
    _isScanning.update(false)
    scan.continuation?.finish()
  }

  // MARK: - Connections

  /// Starts a local connection and returns its current and subsequent states.
  /// Repeated calls while connecting, connected or disconnecting only subscribe.
  /// A connection attempt has no timeout. Cancelling an observer stops its wait.
  /// Call ``cancelPeripheralConnection(_:)`` to stop the attempt or disconnect.
  ///
  /// Passing a handle from another manager returns a single `.failedToConnect`
  /// with `.unknownDevice`. Retrieve its identifier from this manager first.
  @discardableResult
  public func connect(_ peripheral: Peripheral, options: [String: Any]? = nil) async -> StreamOf<PeripheralConnectionState> {
    guard let source = store.source(for: peripheral) else { return failure(.unknownDevice) }
    guard canIssueCommands else { return failure(.notConnected) }
    switch peripheral._connectionState.current {
    case .connecting, .connected, .disconnecting:
      return peripheral._connectionState.stream
    case .disconnected, .failedToConnect:
      break
    }
    // A native connect looks up the peripheral by identifier in the adapter cache.
    // Reject a replaced native device before going into a state that can
    // never accept its callbacks. Retrieve the identifier for a fresh handle.
    if centralManager is CBMCentralManagerNative {
      guard let current = centralManager.retrievePeripherals(withIdentifiers: [source.identifier]).first,
        store.sameDevice(current, source)
      else { return failure(.unknownDevice) }
    }
    connections[source.identifier] = peripheral
    peripheral._connectionState.update(.connecting)
    let stream = peripheral._connectionState.stream
    store.beginConnection(to: peripheral, after: centralManagerDelegate.lastConnectionSequence)
    centralManager.connect(source, options: options)
    return stream
  }

  /// Cancels a pending or established connection. A repeated call subscribes to
  /// the ongoing transition without issuing a second cancellation.
  @discardableResult
  public func cancelPeripheralConnection(_ peripheral: Peripheral) async -> StreamOf<PeripheralConnectionState> {
    guard let source = store.source(for: peripheral) else { return failure(.unknownDevice) }
    switch peripheral._connectionState.current {
    case .disconnected, .failedToConnect, .disconnecting:
      return peripheral._connectionState.stream
    case .connecting, .connected:
      break
    }
    guard canIssueCommands else { return peripheral._connectionState.stream }
    peripheral._connectionState.update(.disconnecting)
    let stream = peripheral._connectionState.stream
    centralManager.cancelPeripheralConnection(source)
    return stream
  }

  private func failure(_ code: CBMError.Code) -> StreamOf<PeripheralConnectionState> {
    StreamOf { continuation in
      continuation.yield(.failedToConnect(CBMError(code)))
      continuation.finish()
    }
  }

  // MARK: - Retrieval and feature support

  /// Returns system-connected devices matching the services. Connect locally
  /// before using a device that was connected by another application.
  ///
  /// Make simulated devices retrievable by identifier. If a simulated connection
  /// is shared, implement `peripheral(_:didDisconnect:)` in the device's spec
  /// delegate. Its default implementation asserts that no connections remain.
  public func retrieveConnectedPeripherals(withServices services: [CBUUID]) async -> [Peripheral] {
    guard canIssueCommands else { return [] }
    var sources = centralManager.retrieveConnectedPeripherals(withServices: services)
    if centralManager is CBMCentralManagerMock, !sources.isEmpty {
      // For other apps' connections the mock returns detached copies. Only
      // instances in its local lookup table accept connect and cancel commands.
      sources = centralManager.retrievePeripherals(withIdentifiers: sources.map(\.identifier))
    }
    return sources.map { store.peripheral(for: $0, executor: executor) }
  }

  /// Returns known devices. A live peripheral always has the same identity within this manager.
  public func retrievePeripherals(withIdentifiers identifiers: [UUID]) async -> [Peripheral] {
    guard canIssueCommands else { return [] }
    return centralManager.retrievePeripherals(withIdentifiers: identifiers).map { store.peripheral(for: $0, executor: executor) }
  }

  /// Returns the known device matching an identifier, if available.
  public func retrievePeripheral(withIdentifier identifier: UUID) async -> Peripheral? {
    await retrievePeripherals(withIdentifiers: [identifier]).first
  }

  #if !os(macOS)
    /// Whether this platform supports the specified central features.
    public static func supports(_ features: CBMCentralManager.Feature) -> Bool {
      CBMCentralManager.supports(features)
    }
  #endif
}

// MARK: - Ordered delegate delivery

extension CentralManager {
  func receive(_ callback: CentralManagerDelegate.Callback) async {
    let manager = centralManager
    switch callback {
    case .state(let state):
      await updateState(state)
      if state != .poweredOn { centralManagerDelegate.didProcessPowerLoss() }
      delegate?.centralManagerDidUpdateState(manager)

    case .restore(let dictionary, let scanID):
      restore(dictionary, scanID: scanID)
      delegate?.centralManager(manager, willRestoreState: dictionary)

    case .discovery(let source, let data, let rssi, let id):
      guard scan?.id == id, centralManagerDelegate.isActiveScan(id) else { return }
      let peripheral = store.peripheral(for: source, executor: executor)
      let firstDiscovery = scan?.seen.insert(source.identifier).inserted == true
      if firstDiscovery {
        _peripheralsScanned.update(_peripheralsScanned.current + [peripheral])
      }
      if firstDiscovery || scan?.allowDuplicates == true {
        scan?.continuation?.yield(peripheral)
      }
      delegate?.centralManager(manager, didDiscover: source, advertisementData: data, rssi: rssi)

    case .connected(let source, let sequence):
      if let peripheral = store.activePeripheral(for: source, sequence: sequence), peripheral._connectionState.current == .connecting {
        connections[source.identifier] = peripheral
        await peripheral.setConnectionState(.connected)
      }
      delegate?.centralManager(manager, didConnect: source)

    case .failed(let source, let error, let sequence):
      if let peripheral = store.activePeripheral(for: source, sequence: sequence),
        peripheral._connectionState.current == .connecting || peripheral._connectionState.current == .disconnecting
      {
        connections[source.identifier] = nil
        let reason = error as? CBMError ?? CBMError(.unknown)
        await peripheral.setConnectionState(.failedToConnect(reason))
      }
      delegate?.centralManager(manager, didFailToConnect: source, error: error)

    case .disconnected(let source, let timestamp, let isReconnecting, let error, let sequence):
      if let peripheral = store.activePeripheral(for: source, sequence: sequence) {
        let reason = error.map { $0 as? CBMError ?? CBMError(.unknown) }
        // A local cancellation may have crossed the system's automatic
        // reconnect. Preserve the original flag for the raw delegate only.
        let resume = isReconnecting && peripheral._connectionState.current != .disconnecting
        if isReconnecting && !resume && manager.state == .poweredOn && (source.state == .connecting || source.state == .connected) {
          manager.cancelPeripheralConnection(source)
        }
        connections[source.identifier] = resume ? peripheral : nil
        // A reconnect starts a new GATT session. Invalidate old work first.
        await peripheral.setConnectionState(.disconnected(reason))
        if resume { peripheral._connectionState.update(.connecting) }
      }
      if let timestamp {
        delegate?.centralManager(manager, didDisconnectPeripheral: source, timestamp: timestamp, isReconnecting: isReconnecting, error: error)
      }
      else {
        delegate?.centralManager(manager, didDisconnectPeripheral: source, error: error)
      }

    case .connection(let event, let source):
      delegate?.centralManager(manager, connectionEventDidOccur: event, for: source)

    case .authorization(let source):
      delegate?.centralManager(manager, didUpdateANCSAuthorizationFor: source)
    }
  }

  private func updateState(_ state: CBMManagerState) async {
    if state != .poweredOn {
      finishScan()
      let active = Array(connections.values)
      connections.removeAll()
      // Native handles become invalid below poweredOff. The mock also
      // discards its peripheral map on power-off.
      if state != .poweredOff || centralManager is CBMCentralManagerMock {
        store = PeripheralStore()
        _peripheralsScanned.update([])
      }
      for peripheral in active {
        await peripheral.setConnectionState(.disconnected(CBMError(.notConnected)))
      }
    }
    else if centralManager is CBMCentralManagerNative, !connections.isEmpty, backendIsReady {
      // The native cancel path looks up restored handles in the adapter cache.
      // Retrieve them again when the manager becomes ready.
      _ = centralManager.retrievePeripherals(withIdentifiers: Array(connections.keys))
    }
    _bleState.update(state)
  }

  private func restore(_ dictionary: [String: Any], scanID: UUID?) {
    let sources = dictionary[CBMCentralManagerRestoredStatePeripheralsKey] as? [CBMPeripheral] ?? []
    for source in sources where source.state != .disconnected {
      connections[source.identifier] = store.peripheral(for: source, executor: executor)
    }
    if let scanID {
      let options = dictionary[CBMCentralManagerRestoredStateScanOptionsKey] as? [String: Any]
      beginScan(id: scanID, options: options, continuation: nil)
    }
  }
}
