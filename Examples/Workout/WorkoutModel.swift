import AsyncCoreBluetooth
import CoreBluetooth
import Foundation
import Observation

private nonisolated let heartRate = BluetoothUUID(assignedNumber: 0x180D)
private nonisolated let measurement = BluetoothUUID(assignedNumber: 0x2A37)

// The first flag selects an 8-bit or little-endian 16-bit rate. Other fields are optional.
private nonisolated func beatsPerMinute(_ packet: Data) throws(BadMeasurement) -> Int {
  var bytes = packet.makeIterator()
  guard let flags = bytes.next(), let low = bytes.next() else { throw BadMeasurement() }
  if flags & 1 == 0 { return Int(low) }
  guard let high = bytes.next() else { throw BadMeasurement() }
  return Int(low) | Int(high) << 8
}

private nonisolated struct BadMeasurement: LocalizedError {
  var errorDescription: String? { "The sensor sent an incomplete heart rate reading." }
}

nonisolated struct Sample: Identifiable {
  let id: Int
  let bpm: Int
  let received: Date
}

// One in-memory workout for the entire app. Only this owner requests a disconnect.
@MainActor @Observable final class Workout {
  let central: CentralManager
  private(set) var device: Peripheral?
  private(set) var samples = [Sample]()
  private(set) var issue: String?
  private var connectedOnce = false
  private var recording: Task<Void, Never>?
  var isRecording: Bool { recording != nil }

  init() async {
    central = await CentralManager()
    await central.start()
  }

  isolated deinit { recording?.cancel() }

  var connectionLabel: String {
    guard let device else { return "Idle" }
    let state = device.connectionState.tracked
    if isRecording && !connectedOnce { return "Connecting" }
    if state == .connecting && connectedOnce { return "Reconnecting" }
    // Leave the failure detail to the message directly below this status.
    if case .failedToConnect = state { return "Failed to connect" }
    if case .disconnected = state { return "Disconnected" }
    return state.description
  }

  func toggleSearch() async {
    guard !isRecording else { return }
    if central.isScanning.current {
      await central.stopScan()
      return
    }
    issue = nil
    let result = await Result { try await central.scanForPeripherals(withServices: [heartRate]) }
    if case .failure(let error) = result { issue = error.localizedDescription }
  }

  func start(_ sensor: Peripheral) {
    guard !isRecording else { return }
    device = sensor
    issue = nil
    connectedOnce = false
    samples.removeAll()

    recording = Task { [weak self, central] in
      await central.stopScan()
      let result = await Result {
        _ = try await central.connect(sensor, options: .init(autoReconnect: true))
        self?.connectedOnce = true

        for try await packet in sensor.notifications(for: measurement, in: heartRate) {
          try Task.checkCancellation()
          let bpm = try beatsPerMinute(packet)
          guard let self else { break }
          self.samples.append(Sample(id: self.samples.count, bpm: bpm, received: .now))
        }
      }

      let cleanup = await Result { try await central.requestDisconnection(from: sensor) }
      if case .failure(let error) = result, !Task.isCancelled {
        self?.issue = error.localizedDescription
      }
      else if case .failure(let error) = cleanup {
        self?.issue = error.localizedDescription
      }
      self?.recording = nil
    }
  }

  func stop() { recording?.cancel() }
}
