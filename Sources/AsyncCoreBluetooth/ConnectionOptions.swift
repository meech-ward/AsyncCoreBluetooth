import CoreBluetooth
import Foundation

/// The options for a new Core Bluetooth connection request.
/// The flags are opt-ins. Only enabled flags are sent to Core Bluetooth.
/// When joining, the set of flags must match the original request exactly.
public struct ConnectionOptions: Sendable, Equatable {
  /// Ask the system to reconnect after losing an established link.
  public var autoReconnect: Bool
  /// Request system alerts while the application is suspended.
  public var notifyOnConnection: Bool
  /// Ask the system to alert the user if the link drops while the app is suspended.
  public var notifyOnDisconnection: Bool
  /// Ask for a system alert when a notification arrives while the app is suspended.
  public var notifyOnNotification: Bool
  /// Delay the start of the native request. This is not a timeout.
  public var startDelay: Duration

  #if !os(macOS)
    /// Bring up classic Bluetooth profiles when the low energy transport connects.
    public var enableTransportBridging = false
    /// Require the Apple Notification Center Service.
    public var requiresANCS = false
  #endif

  /// Configure a new connection. The default flags are off and the request has no start delay.
  public init(
    autoReconnect: Bool = false,
    notifyOnConnection: Bool = false,
    notifyOnDisconnection: Bool = false,
    notifyOnNotification: Bool = false,
    startDelay: Duration = .zero
  ) {
    self.autoReconnect = autoReconnect
    self.notifyOnConnection = notifyOnConnection
    self.notifyOnDisconnection = notifyOnDisconnection
    self.notifyOnNotification = notifyOnNotification
    self.startDelay = startDelay
  }

  // Construct the SDK dictionary only at submission. Never pass it across actors.
  var native: [String: Any]? {
    var result: [String: Any] = [:]
    if autoReconnect { result[CBConnectPeripheralOptionEnableAutoReconnect] = true }
    if notifyOnConnection { result[CBConnectPeripheralOptionNotifyOnConnectionKey] = true }
    if notifyOnDisconnection { result[CBConnectPeripheralOptionNotifyOnDisconnectionKey] = true }
    if notifyOnNotification { result[CBConnectPeripheralOptionNotifyOnNotificationKey] = true }
    if startDelay > .zero {
      result[CBConnectPeripheralOptionStartDelayKey] = startDelay / .seconds(1)
    }
    #if !os(macOS)
      if enableTransportBridging { result[CBConnectPeripheralOptionEnableTransportBridgingKey] = true }
      if requiresANCS { result[CBConnectPeripheralOptionRequiresANCS] = true }
    #endif
    return result.isEmpty ? nil : result
  }
}
