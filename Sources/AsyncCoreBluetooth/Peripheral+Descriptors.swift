import CoreBluetooth

/// All registrations and pending work here are owned by the Bluetooth actor.
@BluetoothActor struct IncludedAndDescriptors {
  struct Registration {
    let raw: CBDescriptor
    let publication: Descriptor.Publication
    var descriptor: Descriptor { publication.handle }
    let characteristic: Characteristic
  }

  let included = PeripheralOperationQueue<[Service]>()
  let discovery = PeripheralOperationQueue<[Descriptor]>()
  let reads = PeripheralOperationQueue<DescriptorValue>()
  let writes = PeripheralOperationQueue<Void>()
  var registrations = [Registration]()

  func registered(_ raw: CBDescriptor) -> Registration? {
    registrations.first { $0.raw === raw }
  }

  mutating func register(_ raw: CBDescriptor, for characteristic: Characteristic) -> Descriptor {
    if let existing = registered(raw) { return existing.descriptor }
    let publication = Descriptor.Publication(uuid: raw.uuid, characteristic: characteristic)
    registrations.append(Registration(raw: raw, publication: publication, characteristic: characteristic))
    return publication.handle
  }

  mutating func invalidateDescriptors(where shouldRemove: (Registration) -> Bool, error: Error) {
    registrations.removeAll { registration in
      guard shouldRemove(registration) else { return false }
      let id = ObjectIdentifier(registration.raw)
      registration.publication.invalidate(error)
      reads.fail(for: id, error: error)
      writes.fail(for: id, error: error)
      return true
    }
  }
}

@BluetoothActor
extension Peripheral.Connection {
  /// Discovers all matching included service instances, including duplicate UUIDs.
  @discardableResult
  public func discoverIncludedServices(
    _ includedServiceUUIDs: [BluetoothUUID]? = nil,
    for service: Service
  ) async throws -> [Service] {
    try validate(service)
    let services = try await perform(peripheral.includedAndDescriptors.included, for: service.service) { peripheral in
      peripheral.cbPeripheral.discoverIncludedServices(includedServiceUUIDs?.map(\.native), for: service.service)
    }
    guard let includedServiceUUIDs, !includedServiceUUIDs.isEmpty else { return services }
    return services.filter { includedServiceUUIDs.contains($0.uuid) }
  }

  /// Discovers the first included service matching the UUID.
  @discardableResult
  public func discoverIncludedService(
    _ includedServiceUUID: BluetoothUUID,
    for service: Service
  ) async throws -> Service {
    guard let included = try await discoverIncludedServices([includedServiceUUID], for: service).first else {
      throw ServiceError.unableToFindServices
    }
    return included
  }

  /// Discovers every descriptor instance on this characteristic, including duplicate UUIDs.
  @discardableResult
  public func discoverDescriptors(for characteristic: Characteristic) async throws -> [Descriptor] {
    try validate(characteristic)
    return try await perform(peripheral.includedAndDescriptors.discovery, for: characteristic.characteristic) {
      peripheral in
      peripheral.cbPeripheral.discoverDescriptors(for: characteristic.characteristic)
    }
  }

  /// Discovers descriptors and returns the first instance matching the UUID.
  ///
  /// Throws ``DescriptorError/unableToFindDescriptors`` if there is no match.
  @discardableResult
  public func discoverDescriptor(
    _ descriptorUUID: BluetoothUUID,
    for characteristic: Characteristic
  ) async throws -> Descriptor {
    guard
      let descriptor = try await discoverDescriptors(for: characteristic).first(where: {
        $0.uuid == descriptorUUID
      })
    else {
      throw DescriptorError.unableToFindDescriptors
    }
    return descriptor
  }

  /// Reads a descriptor and caches its value on success.
  ///
  /// Cancelling the caller stops the wait. An issued read can still update the cache.
  @discardableResult
  public func readValue(for descriptor: Descriptor) async throws -> DescriptorValue {
    let handle = try validatedDescriptor(descriptor)
    return try await perform(peripheral.includedAndDescriptors.reads, for: handle.descriptor) { peripheral in
      peripheral.cbPeripheral.readValue(for: handle.descriptor)
    }
  }

  /// Writes a descriptor and waits for the device to acknowledge the write.
  ///
  /// Read again to refresh the cached value. Configure notifications with
  /// ``setNotifyValue(_:for:)`` instead of writing to a client configuration
  /// descriptor. Cancelling an issued write stops the wait and cannot undo the write.
  public func writeValue(_ value: Data, for descriptor: Descriptor) async throws {
    let handle = try validatedDescriptor(descriptor)
    guard descriptor.uuid != BluetoothUUID(assignedNumber: 0x2902) else {
      throw DescriptorError.clientConfigurationWrite
    }
    let maximum = peripheral.cbPeripheral.maximumWriteValueLength(for: .withResponse)
    guard value.count <= maximum else {
      throw PeripheralOperationError.writeTooLong(maximum: maximum)
    }
    try await perform(peripheral.includedAndDescriptors.writes, for: handle.descriptor) { peripheral in
      peripheral.cbPeripheral.writeValue(value, for: handle.descriptor)
    }
  }

  private func validatedDescriptor(_ descriptor: Descriptor) throws -> DescriptorHandle {
    try validateSession()
    // Registrations are scoped to this peripheral and retired with their characteristic.
    guard descriptor.isValid,
      let registration = peripheral.includedAndDescriptors.registrations.first(where: { $0.descriptor === descriptor })
    else {
      throw PeripheralOperationError.invalidated
    }
    return DescriptorHandle(descriptor: registration.raw)
  }
}

extension Peripheral {
  // MARK: - Ordered delegate events

  func discoveredIncludedServices(_ services: [CBService]?, for service: CBService, error: Error?) {
    guard let parent = registered(service) else { return }
    let queue = includedAndDescriptors.included
    guard error == nil, let services else {
      complete(queue, for: parent.service, with: .failure(error ?? ServiceError.unableToFindServices))
      return
    }

    var included = parent.currentIncludedServices
    for raw in services {
      guard let child = register(raw) else { continue }
      if !included.contains(where: { $0 === child }) { included.append(child) }
    }
    knownServices[ObjectIdentifier(parent.service)]?.setIncludedServices(included)
    complete(queue, for: parent.service, with: .success(included))
  }

  func discoveredDescriptors(_ descriptors: [CBDescriptor]?, for characteristic: CBCharacteristic, error: Error?) {
    guard let parent = registered(characteristic) else { return }
    let queue = includedAndDescriptors.discovery
    guard error == nil, let descriptors else {
      complete(queue, for: parent.characteristic, with: .failure(error ?? DescriptorError.unableToFindDescriptors))
      return
    }

    let discovered = descriptors.map { includedAndDescriptors.register($0, for: parent) }

    // Descriptor discovery is always unfiltered. Retire any replaced instances.
    let live = Set(discovered.map(\.id))
    includedAndDescriptors.invalidateDescriptors(
      where: { $0.characteristic === parent && !live.contains($0.descriptor.id) },
      error: PeripheralOperationError.invalidated
    )
    publication(for: parent)?.setDescriptors(discovered)
    complete(queue, for: parent.characteristic, with: .success(discovered))
  }

  func updatedDescriptor(_ descriptor: CBDescriptor, result: Result<DescriptorValue, Error>) {
    guard let registration = includedAndDescriptors.registered(descriptor) else { return }
    registration.publication.update(result: result)
    complete(includedAndDescriptors.reads, for: registration.raw, with: result)
  }

  func wroteDescriptor(_ descriptor: CBDescriptor, error: Error?) {
    guard let registration = includedAndDescriptors.registered(descriptor) else { return }
    registration.publication.update(writeError: error)
    let result: Result<Void, Error> = error.map(Result.failure) ?? .success(())
    complete(includedAndDescriptors.writes, for: registration.raw, with: result)
  }

  func invalidateIncludedAndDescriptors(
    services: Set<ObjectIdentifier>,
    characteristics: Set<ObjectIdentifier>,
    error: Error
  ) {
    for id in services { includedAndDescriptors.included.fail(for: id, error: error) }
    for id in characteristics { includedAndDescriptors.discovery.fail(for: id, error: error) }
    includedAndDescriptors.invalidateDescriptors(
      where: { characteristics.contains(ObjectIdentifier($0.characteristic.characteristic)) },
      error: error
    )
  }
}
