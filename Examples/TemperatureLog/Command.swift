#if !TRIALS
  import AsyncCoreBluetooth
  import Darwin
  import Dispatch
  import Foundation

  // Use the identifier of a previously discovered Environmental Sensing peripheral.
  // temperature-log <peripheral-uuid> 100 > room.csv
  @main struct TemperatureLog {
    static func main() async {
      let args = CommandLine.arguments
      guard args.count == 3, let id = UUID(uuidString: args[1]), let count = Int(args[2]), count > 0 else {
        report("Usage: temperature-log <peripheral-uuid> <positive-count> > room.csv")
        exit(64)
      }

      report("Logging received samples only. Bluetooth outages can leave gaps. Press Ctrl-C to stop.")
      signal(SIGINT, SIG_IGN)
      let capture = Task {
        try await captureTemperatures(from: id, count: count, using: CentralManager(), to: .standardOutput)
      }
      let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
      interrupt.setEventHandler { capture.cancel() }
      interrupt.activate()
      defer { interrupt.cancel() }

      if case .failure(let error) = await capture.result {
        report("Recording ended early. \(error)")
        exit(error is CancellationError ? 130 : 1)
      }
    }

    private static func report(_ message: String) {
      try? FileHandle.standardError.write(contentsOf: Data("\(message)\n".utf8))
    }
  }
#endif
