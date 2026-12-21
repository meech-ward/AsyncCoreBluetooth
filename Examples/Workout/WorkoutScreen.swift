import AsyncCoreBluetooth
import Charts
import CoreBluetooth
import Foundation
import SwiftUI

#if !TRIALS
  @main struct PulseJournal: App {
    // Every window awaits the same manager and recording task.
    private let opening = Task { await Workout() }
    @State private var workout: Workout?

    var body: some Scene {
      WindowGroup {
        if let workout {
          WorkoutScreen(workout: workout)
        }
        else {
          ProgressView("Preparing Bluetooth")
            .task { workout = await opening.value }
        }
      }
    }
  }
#endif

struct WorkoutScreen: View {
  let workout: Workout
  @State var showChart = true

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        Label("Heart rate", systemImage: "heart.fill")
          .font(.largeTitle.bold())
          .foregroundStyle(.pink)

        if let sensor = workout.device {
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(name(of: sensor)).font(.headline)
              Text(workout.connectionLabel).foregroundStyle(.secondary)
            }
            Spacer()
            if workout.isRecording {
              Button("End workout", role: .destructive) { workout.stop() }
            }
          }
        }
        else {
          Text("No sensor selected").foregroundStyle(.secondary)
        }
        if let issue = workout.issue {
          Label(issue, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
        }
        if !workout.isRecording && !workout.samples.isEmpty {
          Label("Workout ended", systemImage: "stop.circle")
        }
        if let last = workout.samples.last {
          summary(last)
        }
        else if workout.isRecording {
          ProgressView("Waiting for the first reading")
        }
        if !workout.isRecording {
          sensorPicker
        }
      }
      .frame(maxWidth: 540, alignment: .leading)
      .padding(24)
      .frame(maxWidth: .infinity)
    }
    #if os(macOS)
      .frame(minWidth: 400, minHeight: 480)
    #endif
  }

  private func summary(_ last: Sample) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Last reading · \(last.received, style: .relative) ago")
        .foregroundStyle(.secondary)
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(last.bpm, format: .number)
          .font(.system(size: 58, weight: .bold, design: .rounded))
          .monospacedDigit()
        Text("BPM").font(.headline).foregroundStyle(.secondary)
        Spacer()
        Text("^[\(workout.samples.count) sample](inflect: true)").font(.callout)
      }

      // The chart reads the same workout history as the counter. Closing it cannot stop recording.
      DisclosureGroup("Recent readings", isExpanded: $showChart) {
        Chart(Array(workout.samples.suffix(30))) { sample in
          PointMark(x: .value("Sample", sample.id + 1), y: .value("BPM", sample.bpm))
            .foregroundStyle(.pink)
        }
        .frame(height: 150)
        .padding(.top, 10)
      }
    }
    .padding(20)
    .background(.quaternary, in: RoundedRectangle(cornerRadius: 20))
  }

  private func name(of device: Peripheral) -> String {
    device.name.tracked ?? "Sensor \(device.identifier.uuidString.prefix(6))"
  }

  @ViewBuilder private var sensorPicker: some View {
    let central = workout.central
    switch central.bleState.tracked {
    case .poweredOn:
      let searching = central.isScanning.tracked
      HStack {
        Text("Nearby sensors").font(.headline)
        Spacer()
        Button(searching ? "Stop search" : "Find sensors") {
          Task { await workout.toggleSearch() }
        }
      }
      if searching && central.peripheralsScanned.tracked.isEmpty {
        ProgressView("Looking for heart rate monitors")
      }
      ForEach(central.peripheralsScanned.tracked) { device in
        HStack {
          Text(name(of: device))
          Spacer()
          Button("Start workout") { workout.start(device) }
            .buttonStyle(.borderedProminent)
            .disabled(device.connectionState.tracked == .disconnecting)
        }
      }
    case .poweredOff: Text("Turn on Bluetooth to find your sensor.")
    case .unauthorized: Text("Allow Bluetooth access in Settings to find your sensor.")
    case .unsupported: Text("Bluetooth is unavailable on this device.")
    case .unknown, .resetting: ProgressView("Checking Bluetooth")
    @unknown default: Text("Bluetooth is unavailable.")
    }
  }
}
