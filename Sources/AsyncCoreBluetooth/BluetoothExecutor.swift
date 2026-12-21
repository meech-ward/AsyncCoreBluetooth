import Dispatch

/// The native delegate, central and its peripherals share a single serial
/// queue. Enqueue ordinary dispatch blocks so tools can also track the ordering
/// between actor jobs and callbacks when the queue switches worker threads.
final class BluetoothExecutor: SerialExecutor {
  let queue: DispatchSerialQueue

  init(label: String, target: DispatchQueue? = nil) {
    queue = DispatchSerialQueue(label: label, target: target)
  }

  func enqueue(_ job: consuming ExecutorJob) {
    let pending = UnownedJob(job)
    queue.async {
      pending.runSynchronously(on: self.asUnownedSerialExecutor())
    }
  }

  func checkIsolated() {
    dispatchPrecondition(condition: .onQueue(queue))
  }
}
