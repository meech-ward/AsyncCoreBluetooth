import CoreBluetooth
import CoreBluetoothMock

extension Peripheral {
  /// Discovers all services or just the requested UUIDs. Returns the first
  /// discovered instance for each UUID. Use `discoverServiceInstances(_:)`
  /// to access multiple services of the same type.
  @discardableResult
  public func discoverServices(_ serviceUUIDs: [CBUUID]?) async throws -> [CBUUID: Service] {
    let instances = try await discoverServiceInstances(serviceUUIDs)
    return Dictionary(instances.map { ($0.service.uuid, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// Returns all matching service instances, including repeated UUIDs, in discovery order.
  @discardableResult
  public func discoverServiceInstances(_ serviceUUIDs: [CBUUID]?) async throws -> [Service] {
    try requireConnected()
    let instances = try await perform(serviceDiscoveries, for: self) { peripheral in
      peripheral.cbPeripheral.discoverServices(serviceUUIDs)
    }
    guard let serviceUUIDs, !serviceUUIDs.isEmpty else { return instances }
    return instances.filter { serviceUUIDs.contains($0.service.uuid) }
  }

  /// Discovers the first service matching this UUID.
  @discardableResult
  public func discoverService(_ serviceUUID: CBUUID) async throws -> Service {
    guard let service = try await discoverServiceInstances([serviceUUID]).first else {
      throw ServiceError.unableToFindServices
    }
    return service
  }

  /// Retained for source compatibility with 0.3.3. This method does nothing.
  public func discoverIncludedServices(_ includedServiceUUIDs: [CBUUID]?, for service: Service) {}

  /// Discovers all characteristics or just the requested UUIDs on this service.
  /// Returns the first discovered instance for each UUID.
  @discardableResult
  public func discoverCharacteristics(_ characteristicUUIDs: [CBUUID]?, for service: Service) async throws -> [CBUUID: Characteristic] {
    let instances = try await discoverCharacteristicInstances(characteristicUUIDs, for: service)
    return Dictionary(instances.map { ($0.characteristic.uuid, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// Returns all matching characteristic instances on this service, including
  /// repeated UUIDs. Rediscovery preserves live handles and their observers.
  @discardableResult
  public func discoverCharacteristicInstances(_ characteristicUUIDs: [CBUUID]?, for service: Service) async throws -> [Characteristic] {
    try validate(service)
    let raw = service.service
    let instances = try await perform(characteristicDiscoveries, for: raw) { peripheral in
      peripheral.cbPeripheral.discoverCharacteristics(characteristicUUIDs, for: raw)
    }
    guard let characteristicUUIDs, !characteristicUUIDs.isEmpty else { return instances }
    return instances.filter { characteristicUUIDs.contains($0.characteristic.uuid) }
  }

  /// Discovers the first characteristic matching this UUID on this service.
  @discardableResult
  public func discoverCharacteristic(_ characteristicUUID: CBUUID, for service: Service) async throws -> Characteristic {
    guard let characteristic = try await discoverCharacteristicInstances([characteristicUUID], for: service).first else {
      throw CharacteristicError.unableToFindCharacteristics
    }
    return characteristic
  }

  func validate(_ service: Service) throws {
    try requireConnected()
    let raw = service.service
    guard knownServices[ObjectIdentifier(raw)] === service else { throw PeripheralOperationError.invalidated }

    // The adapter cannot route a discovery callback for a service it has dropped.
    if cbPeripheral is CBMPeripheralNative || cbPeripheral is CBMPeripheralMock {
      guard cbPeripheral.services?.contains(where: { $0 === raw || $0.isEqual(raw) }) == true else {
        throw PeripheralOperationError.invalidated
      }
    }
  }

  func validate(_ characteristic: Characteristic) throws {
    try requireConnected()
    guard knownCharacteristics[ObjectIdentifier(characteristic.characteristic)] === characteristic else {
      throw PeripheralOperationError.invalidated
    }
  }

  // When comparing native wrappers, isEqual compares the wrapped CBService
  // or CBCharacteristic.
  // Keep the original handle as the stable key. UUIDs describe types only.
  func registered(_ raw: CBMService) -> Service? {
    knownServices[ObjectIdentifier(raw)] ?? knownServices.values.first { $0.service.isEqual(raw) }
  }

  func registered(_ raw: CBMCharacteristic) -> Characteristic? {
    knownCharacteristics[ObjectIdentifier(raw)] ?? knownCharacteristics.values.first { $0.characteristic.isEqual(raw) }
  }

  func register(_ raw: CBMService) -> Service? {
    if let existing = registered(raw) { return existing }
    // A delayed discovery can contain a service already invalidated in this
    // session. Keep weak references so stale snapshots cannot revive it.
    guard !retiredServices.allObjects.contains(where: { $0 === raw || $0.isEqual(raw) }) else { return nil }
    let service = Service(service: raw, peripheral: self)
    knownServices[ObjectIdentifier(raw)] = service
    return service
  }

  func discoveredServices(_ services: [CBMService]?, error: Error?) {
    guard let services, error == nil else {
      complete(serviceDiscoveries, for: self, with: .failure(error ?? ServiceError.unableToFindServices))
      return
    }
    var all = _services.current ?? []
    for raw in services {
      guard let service = register(raw) else { continue }
      if !all.contains(where: { $0 === service }) { all.append(service) }
    }
    _services.update(all)
    complete(serviceDiscoveries, for: self, with: .success(all))
  }

  func discoveredCharacteristics(_ characteristics: [DiscoveredCharacteristic]?, for raw: CBMService, error: Error?) {
    guard let service = registered(raw) else { return }
    guard let characteristics, error == nil else {
      complete(characteristicDiscoveries, for: service.service, with: .failure(error ?? CharacteristicError.unableToFindCharacteristics))
      return
    }
    var all = service.currentCharacteristics
    for discovered in characteristics {
      let raw = discovered.characteristic
      if registered(raw) != nil { continue }
      let characteristic = Characteristic(characteristic: raw, service: service, isNotifying: discovered.isNotifying)
      knownCharacteristics[ObjectIdentifier(raw)] = characteristic
      all.append(characteristic)
    }
    service.setCharacteristics(all)
    complete(characteristicDiscoveries, for: service.service, with: .success(all))
  }

  func invalidateServices(_ services: [CBMService], error: Error) {
    if peripheralDelegate != nil {
      for raw in services {
        retiredServices.add(raw)
        if let canonical = registered(raw)?.service, raw !== canonical { retiredServices.add(canonical) }
      }
    }
    let removed = Set(services.compactMap { registered($0).map { ObjectIdentifier($0.service) } })
    guard !removed.isEmpty else { return }

    let characteristics = Set(
      removed.flatMap { id in
        knownServices[id]?.currentCharacteristics.map { ObjectIdentifier($0.characteristic) } ?? []
      }
    )
    discardPendingWrites(for: characteristics)
    for id in characteristics {
      knownCharacteristics.removeValue(forKey: id)?.invalidate(error)
      ambiguousReads.remove(id)
      reads.fail(for: id, error: error)
      writes.fail(for: id, error: error)
      notificationChanges.fail(for: id, error: error)
    }
    for id in removed {
      knownServices.removeValue(forKey: id)?.invalidate(error)
      characteristicDiscoveries.fail(for: id, error: error)
    }
    if peripheralDelegate != nil {
      let remaining = (_services.current ?? []).filter { !removed.contains(ObjectIdentifier($0.service)) }
      _services.update(remaining)
    }
  }
}
