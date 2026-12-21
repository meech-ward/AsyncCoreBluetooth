import CoreBluetooth
import Foundation
import Testing

@testable import AsyncCoreBluetooth

struct ConnectionOptionsTests {
  @Test("A new request encodes fractional seconds separately from automatic reconnect")
  func submission() throws {
    let options = ConnectionOptions(autoReconnect: true, notifyOnDisconnection: true, startDelay: .milliseconds(250))
    let native = try #require(options.native)
    #expect(native[CBConnectPeripheralOptionEnableAutoReconnect] as? Bool == true)
    #expect(native[CBConnectPeripheralOptionNotifyOnDisconnectionKey] as? Bool == true)
    #expect(native[CBConnectPeripheralOptionStartDelayKey] as? Double == 0.25)
    #expect(native.count == 3)
    #expect(ConnectionOptions().native == nil)
    let flags = try #require(ConnectionOptions(autoReconnect: true).native)
    #expect(Array(flags.keys) == [CBConnectPeripheralOptionEnableAutoReconnect])
  }

  @Test("Two callers can require the same flags, but only the first can delay starting")
  func join() throws {
    let initial = ConnectionOptions(autoReconnect: true, startDelay: .seconds(1))
    let second = ConnectionOptions(autoReconnect: true)
    try second.checkJoin(existing: initial)
    #expect(throws: CentralManager.RequestError.startDelayRequiresNewConnection) {
      try initial.checkJoin(existing: initial)
    }
    #expect(throws: CentralManager.RequestError.conflictingConnectionOptions) {
      try ConnectionOptions().checkJoin(existing: initial)
    }
    #expect(throws: CentralManager.RequestError.unknownConnectionOptions) {
      try second.checkJoin(existing: nil)
    }
  }
}
