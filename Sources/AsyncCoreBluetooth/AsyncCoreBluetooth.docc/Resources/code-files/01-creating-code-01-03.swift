import AsyncCoreBluetooth
import AsyncObservable
import CoreBluetooth
import CoreBluetoothMock

actor DeviceFinder {
  private let central = CentralManager()

  private func waitForBluetooth() async throws -> Bool {
    for await state in await central.start() {
      try Task.checkCancellation()
      if state == .poweredOn { return true }
      if state == .unauthorized || state == .unsupported { return false }
    }
    try Task.checkCancellation()
    return false
  }

  private func firstDevice() async throws -> Peripheral? {
    guard try await waitForBluetooth() else { return nil }
    let scan = try await central.scanForPeripheralsStream(
      withServices: [CBUUID(string: "180F")]
    )
    let device = await scan.first(where: { _ in true })
    await central.stopScan()
    try Task.checkCancellation()
    return device
  }

  func connectedBattery() async throws -> Peripheral? {
    guard let device = try await firstDevice() else { return nil }
    for await state in await central.connect(device) {
      if Task.isCancelled { break }
      switch state {
      case .connecting:
        continue
      case .connected:
        return device
      case .failedToConnect(let error):
        throw error
      case .disconnected(let error):
        if let error { throw error }
        return nil
      case .disconnecting:
        return nil
      }
    }
    await disconnect(device)
    try Task.checkCancellation()
    return nil
  }

  func disconnect(_ device: Peripheral) async {
    await central.cancelPeripheralConnection(device)
  }
}
