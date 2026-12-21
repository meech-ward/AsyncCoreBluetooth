internal import AsyncObservable
import CoreBluetooth
import Foundation

extension Peripheral {
  /// Identifies one live peripheral delegate, including one created for an
  /// already-connected peripheral. Has no dependency on a particular connect call.
  public struct Session: Hashable, Sendable {
    let id: UUID
  }
}

@BluetoothActor
extension Peripheral.Connection {
  /// Discovers all matching service instances in order. UUIDs can repeat.
  @discardableResult
  public func discoverServices(_ serviceUUIDs: [BluetoothUUID]? = nil) async throws -> [Service] {
    try validateSession()
    let instances = try await perform(peripheral.serviceDiscoveries, for: peripheral) { peripheral in
      peripheral.cbPeripheral.discoverServices(serviceUUIDs?.map(\.native))
    }
    try Task.checkCancellation()
    let matches: [Service]
    if let serviceUUIDs, !serviceUUIDs.isEmpty {
      matches = instances.filter { serviceUUIDs.contains($0.uuid) }
    }
    else {
      matches = instances
    }
    guard isCurrent, matches.allSatisfy({ $0.isValid }) else { throw PeripheralOperationError.invalidated }
    return matches
  }

  /// Discovers the first service matching this UUID.
  @discardableResult
  public func discoverService(_ serviceUUID: BluetoothUUID) async throws -> Service {
    guard let service = try await discoverServices([serviceUUID]).first else {
      throw ServiceError.unableToFindServices
    }
    return service
  }

  /// Returns all matching characteristic instances on this service, including
  /// repeated UUIDs. Rediscovery preserves live handles and their packet readers.
  @discardableResult
  public func discoverCharacteristics(
    _ characteristicUUIDs: [BluetoothUUID]? = nil,
    for service: Service
  ) async throws -> [Characteristic] {
    try validate(service)
    let raw = service.service
    let instances = try await perform(peripheral.characteristicDiscoveries, for: raw) { peripheral in
      peripheral.cbPeripheral.discoverCharacteristics(characteristicUUIDs?.map(\.native), for: raw)
    }
    // A service can vanish in the same callback batch as discovery. Even an
    // empty result belongs to the particular service that was just queried.
    try validate(service)
    guard let characteristicUUIDs, !characteristicUUIDs.isEmpty else { return instances }
    return instances.filter { characteristicUUIDs.contains($0.uuid) }
  }

  /// Discovers the first characteristic matching this UUID on this service.
  @discardableResult
  public func discoverCharacteristic(
    _ characteristicUUID: BluetoothUUID,
    for service: Service
  ) async throws -> Characteristic {
    guard let characteristic = try await discoverCharacteristics([characteristicUUID], for: service).first
    else {
      throw CharacteristicError.unableToFindCharacteristics
    }
    return characteristic
  }

  func validate(_ service: Service) throws {
    try validateSession()
    let raw = service.service
    guard peripheral.knownServices[ObjectIdentifier(raw)]?.handle === service else {
      throw PeripheralOperationError.invalidated
    }
  }

  func validate(_ characteristic: Characteristic) throws {
    try validateSession()
    guard peripheral.knownCharacteristics[ObjectIdentifier(characteristic.characteristic)]?.handle === characteristic
    else {
      throw PeripheralOperationError.invalidated
    }
  }
}

extension Peripheral {
  func registered(_ raw: CBService) -> Service? {
    knownServices[ObjectIdentifier(raw)]?.handle
  }

  func registered(_ raw: CBCharacteristic) -> Characteristic? {
    publication(for: raw)?.handle
  }

  func publication(for raw: CBCharacteristic) -> Characteristic.Publication? {
    knownCharacteristics[ObjectIdentifier(raw)]
  }

  // Never mutate another peripheral's handle or a retired handle which shares
  // the same native attribute identity with its replacement.
  func publication(for handle: Characteristic) -> Characteristic.Publication? {
    guard let entry = knownCharacteristics[ObjectIdentifier(handle.characteristic)], entry.handle === handle else {
      return nil
    }
    return entry
  }

  func register(_ raw: CBService) -> Service? {
    if let existing = registered(raw) { return existing }
    // A delayed discovery can contain a service already invalidated in this
    // session. Keep weak references so stale snapshots cannot revive it.
    guard !retiredServices.allObjects.contains(where: { $0 === raw }) else { return nil }
    let service = Service.Publication(service: raw, peripheral: self)
    knownServices[ObjectIdentifier(raw)] = service
    return service.handle
  }

  func discoveredServices(_ services: [CBService]?, error: Error?) {
    guard let services, error == nil else {
      complete(serviceDiscoveries, for: self, with: .failure(error ?? ServiceError.unableToFindServices))
      return
    }
    var all = self.services.current ?? []
    for raw in services {
      guard let service = register(raw) else { continue }
      if !all.contains(where: { $0 === service }) { all.append(service) }
    }
    _services.send(all)
    complete(serviceDiscoveries, for: self, with: .success(all))
  }

  func discoveredCharacteristics(_ characteristics: [DiscoveredCharacteristic]?, for raw: CBService, error: Error?) {
    guard let service = registered(raw) else { return }
    guard let characteristics, error == nil else {
      complete(
        characteristicDiscoveries,
        for: service.service,
        with: .failure(error ?? CharacteristicError.unableToFindCharacteristics)
      )
      return
    }
    var all = service.currentCharacteristics
    for discovered in characteristics {
      let raw = discovered.characteristic
      if registered(raw) != nil { continue }
      let characteristic = Characteristic.Publication(
        characteristic: raw,
        service: service,
        isNotifying: discovered.isNotifying
      )
      knownCharacteristics[ObjectIdentifier(raw)] = characteristic
      all.append(characteristic.handle)
    }
    knownServices[ObjectIdentifier(service.service)]?.setCharacteristics(all)
    complete(characteristicDiscoveries, for: service.service, with: .success(all))
  }

  func invalidateServices(_ services: [CBService], error: Error, packetError: Error?) {
    if peripheralDelegate != nil {
      for raw in services {
        retiredServices.add(raw)
      }
    }
    var removed = Set(services.compactMap { registered($0).map { ObjectIdentifier($0.service) } })
    guard !removed.isEmpty else { return }

    // Included services can also be top-level services or be referenced by a
    // second live parent. Retire only descendants no longer reachable.
    let roots = (self.services.current ?? []).filter { !removed.contains(ObjectIdentifier($0.service)) }
    var reachable = Set<ObjectIdentifier>()
    var pending = roots
    while let service = pending.popLast() {
      let id = ObjectIdentifier(service.service)
      guard !removed.contains(id), reachable.insert(id).inserted else { continue }
      let children = service.currentIncludedServices
      let kept = children.filter { !removed.contains(ObjectIdentifier($0.service)) }
      if kept.count != children.count { knownServices[id]?.setIncludedServices(kept) }
      pending.append(contentsOf: kept)
    }
    removed.formUnion(knownServices.keys.filter { !reachable.contains($0) })
    let characteristics = Set(
      removed.flatMap { id in
        knownServices[id]?.handle.currentCharacteristics.map { ObjectIdentifier($0.characteristic) } ?? []
      }
    )
    invalidateIncludedAndDescriptors(services: removed, characteristics: characteristics, error: error)
    failPendingWrites(for: characteristics, error: error)
    for id in characteristics {
      knownCharacteristics.removeValue(forKey: id)?.invalidate(error, packetError: packetError)
      ambiguousReads.remove(id)
      reads.fail(for: id, error: error)
      writes.fail(for: id, error: error)
      notificationChanges.fail(for: id, error: error)
    }
    for id in removed {
      knownServices.removeValue(forKey: id)?.invalidate(error)
      characteristicDiscoveries.fail(for: id, error: error)
    }
    if peripheralDelegate != nil { _services.send(roots) }
  }
}
