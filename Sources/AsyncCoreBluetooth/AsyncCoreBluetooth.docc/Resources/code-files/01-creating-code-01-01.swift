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
}
