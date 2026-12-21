import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth

@Test func aliasesKeepTheirWidthAndShareOneDictionaryKey() throws {
  let assigned = BluetoothUUID(assignedNumber: 0x180D)
  let expanded = try #require(BluetoothUUID(string: "0000180d-0000-1000-8000-00805f9b34fb"))
  let aliases = [
    assigned,
    try #require(BluetoothUUID(string: "0000180D")),
    expanded,
  ]
  #expect(aliases.map(\.data.count) == [2, 4, 16])
  #expect(assigned.data == Data([0x18, 0x0D]))
  #expect(Set(aliases).count == 1)
  #expect([assigned: "heart rate"][expanded] == "heart rate")
  for id in aliases {
    #expect(BluetoothUUID(id.native).data == id.data)
    #expect(BluetoothUUID(data: id.data)?.uuidString == id.uuidString)
  }
}

@Test func malformedIdentifiersAreRejectedBeforeCallingTheSDK() {
  for text in ["", "180", " 180D", "0x180D", "GGGG", "１８", "0000180Z-0000-1000-8000-00805F9B34FB"] {
    #expect(BluetoothUUID(string: text) == nil)
  }
  for length in [0, 1, 3, 5, 15, 17] {
    #expect(BluetoothUUID(data: Data(count: length)) == nil)
  }
}

@Test func advertisedServiceDataIsAccessibleThroughAnAlias() throws {
  let id = CBUUID(string: "0000180D-0000-1000-8000-00805F9B34FB")
  let bytes = Data([1, 2])
  let key = CBAdvertisementDataServiceDataKey
  let field = try #require(AdvertisementDataValue(key: key, value: [id: bytes] as NSDictionary))
  guard case .serviceData(_, let values) = field else {
    Issue.record("Expected a service data field")
    return
  }
  #expect(values[BluetoothUUID(assignedNumber: 0x180D)] == bytes)
  #expect((field.originalValue as? [CBUUID: Data]) == [id: bytes])
}
