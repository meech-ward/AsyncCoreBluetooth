import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth

// On the hardware bench, implementing both selectors made macOS choose the
// legacy callback. That callback cannot tell a listener to wait for a reconnect.
@BluetoothActor
@Test("The SDK sees only the disconnect callback that carries the reconnect decision")
func disconnectSelector() {
  let central = CentralManager()
  let detailed = #selector(
    CBCentralManagerDelegate.centralManager(_:didDisconnectPeripheral:timestamp:isReconnecting:error:)
  )
  let legacy = #selector(CBCentralManagerDelegate.centralManager(_:didDisconnectPeripheral:error:))
  let delegates = [
    CentralManagerDelegate(centralManager: central),
    RestoringCentralManagerDelegate(centralManager: central),
  ]
  for delegate in delegates {
    #expect(delegate.responds(to: detailed))
    #expect(!delegate.responds(to: legacy))
  }
}
