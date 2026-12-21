import CoreBluetooth
@testable import CoreBluetoothMock
import Testing

@testable import AsyncCoreBluetooth

// Supply the system's state without opening a radio or changing CBM internals.
private final class Subscribed: CBMutableCharacteristic {
  override var isNotifying: Bool { true }
}

extension BluetoothTests {
  struct RestoredNotificationTests {
    @Test("Restoration reads notification state from the correct native instance")
    func duplicateTypes() throws {
      let id = CBUUID(string: "2A19")
      let first = CBMutableCharacteristic(type: id, properties: [.notify, .read], value: nil, permissions: .readable)
      let second = Subscribed(type: id, properties: [.notify, .read], value: nil, permissions: .readable)
      let native = CBMutableService(type: CBUUID(string: "180F"), primary: true)
      native.characteristics = [first, second]
      let device = CBMPeripheralPreview(CBMPeripheralSpec.simulatePeripheral().build(), state: .connected)
      let wrapper = CBMServiceNative(native, in: device)
      let fields = try #require(wrapper.characteristics)
      // Some adapters append in discovery order. Snapshot in reverse order
      // to prove that notification state travels with each attribute.
      let values = fields.reversed().map(DiscoveredCharacteristic.init)
      #expect(values.map(\.isNotifying) == [true, false])
      #expect(values.first?.characteristic === fields.last)
    }
  }
}
