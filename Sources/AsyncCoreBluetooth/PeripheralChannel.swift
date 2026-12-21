import CoreBluetooth

@BluetoothActor
extension Peripheral.Connection {
  /// Opens an L2CAP channel on a connected native peripheral.
  ///
  /// The caller owns the channel. Raw streams require AsyncCoreBluetoothInterop.
  /// Never wait for stream I/O on the Bluetooth actor. Open requests run in
  /// order because a failed callback may carry no channel or PSM. Cancellation
  /// releases the waiter. An eventual channel for a cancelled request is closed.
  public func openL2CAPChannel(_ psm: CBL2CAPPSM) async throws -> L2CAPChannel {
    try validateSession()
    return try await perform(peripheral.channelRequests, for: peripheral) { peripheral in
      peripheral.openingPSM = psm
      peripheral.peripheralDelegate?.pendingChannelPSM = psm
      peripheral.cbPeripheral.openL2CAPChannel(psm)
    }
  }
}

extension Peripheral {
  func openedChannel(_ channel: CBL2CAPChannel?, error: Error?) {
    if let channel, channel.psm != openingPSM { return }
    let result: Result<L2CAPChannel, Error>
    if let error {
      result = .failure(error)
    }
    else if let channel {
      if channelRequests.isCancelled(for: self, sequence: callbackSequence) {
        channel.inputStream.close()
        channel.outputStream.close()
      }
      result = .success(L2CAPChannel(channel))
    }
    else {
      result = .failure(PeripheralOperationError.missingL2CAPChannel)
    }
    complete(channelRequests, for: self, with: result)
  }
}
