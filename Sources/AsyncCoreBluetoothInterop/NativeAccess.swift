import AsyncCoreBluetooth
import CoreBluetooth

extension CentralManager {
  /// Starts the manager if necessary and gives synchronous access on BluetoothActor.
  /// Never replace the native delegate or issue scans or connections behind the manager.
  /// The closure cannot coordinate a command whose reply arrives after it returns.
  public func withUnsafeCBCentralManager<Result: Sendable>(
    _ body: @BluetoothActor (CBCentralManager) throws -> Result
  ) rethrows -> Result {
    try body(centralManager)
  }

  /// Forward native callbacks on BluetoothActor. Register before start() to observe startup.
  /// The manager retains this observer until replaced or cleared with nil. Callback payloads
  /// include live SDK objects. Do not change their delegates or issue competing commands.
  public func setForwardingDelegate(_ observer: sending CBCentralManagerDelegate?) {
    delegate = observer
  }
}

extension Peripheral {
  /// Synchronously inspect a live peripheral on BluetoothActor. Do not retain it,
  /// replace its delegate, or issue operations that compete with the wrapper.
  /// A raw read can accidentally complete another task's request.
  public func withUnsafeCBPeripheral<Result: Sendable>(
    _ body: @BluetoothActor (CBPeripheral) throws -> Result
  ) rethrows -> Result {
    try body(cbPeripheral)
  }

  /// Forward native callbacks after the wrapper processes them on BluetoothActor.
  /// The peripheral retains this observer until replaced or cleared with nil.
  /// The SDK objects are live. Use packets(capacity:) for immutable samples.
  public func setForwardingDelegate(_ observer: sending CBPeripheralDelegate?) {
    delegate = observer
  }
}

extension Characteristic {
  /// Inspect the live SDK object on BluetoothActor. Its value may already have changed.
  /// Do not retain it or use its service to bypass the peripheral's command queue.
  public func withUnsafeCBCharacteristic<Result: Sendable>(
    _ body: @BluetoothActor (CBCharacteristic) throws -> Result
  ) rethrows -> Result {
    try body(characteristic)
  }
}

extension L2CAPChannel {
  /// Synchronously access the native channel. Never wait for a read or a write here.
  /// Every manager shares this actor. Native stream scheduling, partial I/O and
  /// closure belong to the client. Do not retain the channel's peer.
  public func withUnsafeCBL2CAPChannel<Result: Sendable>(
    _ body: @BluetoothActor (CBL2CAPChannel) throws -> Result
  ) rethrows -> Result {
    try body(native)
  }
}
