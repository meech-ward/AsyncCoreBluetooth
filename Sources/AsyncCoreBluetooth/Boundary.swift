import CoreBluetooth
import Foundation

/// The manager, all handle objects, SDK calls and delegate callbacks use one queue.
@globalActor public actor BluetoothActor {
  public static let shared = BluetoothActor()
  nonisolated let executor = BluetoothExecutor(label: "AsyncCoreBluetooth.native")
  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    executor.asUnownedSerialExecutor()
  }
}

/// A Sendable copy of an assigned or full Core Bluetooth UUID.
public struct BluetoothUUID: Hashable, Sendable {
  /// The UUID bytes in Core Bluetooth order, most significant byte first.
  public let data: Data
  /// Copy a native Bluetooth UUID so you can pass it between actors.
  public init(_ source: CBUUID) {
    // Keep the SDK owner alive until its bytes have bridged to Swift.
    data = withExtendedLifetime(source) { source.data }
  }

  /// A 16-bit Bluetooth assigned number, for example 0x180D.
  public init(assignedNumber: UInt16) {
    data = Data([UInt8(assignedNumber >> 8), UInt8(assignedNumber & 0xFF)])
  }

  /// Parse four or eight ASCII hex digits, or a full hyphenated UUID.
  public init?(string: String) {
    switch string.utf8.count {
    case 4, 8:
      guard string.unicodeScalars.allSatisfy(\.properties.isASCIIHexDigit) else { return nil }
      self.init(CBUUID(string: string))
    case 36:
      guard let uuid = UUID(uuidString: string) else { return nil }
      self.init(CBUUID(nsuuid: uuid))
    default:
      return nil
    }
  }

  /// Accept 2, 4 or 16 bytes in CBUUID.data order, most significant byte first.
  public init?(data: Data) {
    guard data.count == 2 || data.count == 4 || data.count == 16 else { return nil }
    self.init(CBUUID(data: data))
  }

  /// Use `data` on this value when reading bytes. Avoid chaining `native.data`
  /// on a temporary Core Bluetooth object.
  public var native: CBUUID { CBUUID(data: data) }
  /// The string representation returned by Core Bluetooth.
  public var uuidString: String { native.uuidString }
  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.native == rhs.native }
  public func hash(into hasher: inout Hasher) { hasher.combine(native) }
}

/// Identity of a successfully opened native channel. Access the raw channel via
/// AsyncCoreBluetoothInterop. Never block the shared Bluetooth actor on stream I/O.
@BluetoothActor public final class L2CAPChannel {
  package let native: CBL2CAPChannel

  /// The peer reported by Core Bluetooth when it opened this channel.
  public nonisolated let peerIdentifier: UUID
  /// Protocol/service multiplexer for the channel.
  public nonisolated let psm: CBL2CAPPSM

  init(_ channel: CBL2CAPChannel) {
    native = channel
    peerIdentifier = channel.peer.identifier
    psm = channel.psm
  }
}
