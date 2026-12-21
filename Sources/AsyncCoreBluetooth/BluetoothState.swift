import AsyncObservable
import Foundation
import Observation
import os

/// A single writer on the Bluetooth executor, with independent readers on any
/// executor. Reading a snapshot or registering a stream never requires a UI.
typealias BluetoothState<Value: Sendable> = BluetoothStorage<Value, Value>
typealias BluetoothReading<Value: Sendable> = BluetoothStorage<Value?, Value>

extension BluetoothStorage: AsyncObservableReadOnly where Stored == Element {}
extension BluetoothStorage: AsyncObservableUnwrappedStreamReadOnly where Stored == Element? {}

final class BluetoothStorage<Stored: Sendable, Element: Sendable>: Sendable {
  typealias T = Element
  private typealias Listener = StreamOf<Element>.Continuation

  // Observation tracks this signal. The payload itself lives only in storage.
  @MainActor @Observable
  fileprivate final class Display {
    var revision: UInt64 = 0

    nonisolated init() {}
  }

  // An observable read requests one invalidation. The view's next read
  // renews that request. After the last read at most one task remains.
  private enum Refresh: Sendable {
    case idle, armed, pending
  }

  private struct State: Sendable {
    var value: Stored
    var display: Display?
    var refresh = Refresh.idle
    var listeners: [UUID: Listener] = [:]
  }

  private let storage: OSAllocatedUnfairLock<State>
  private let element: @Sendable (Stored) -> Element?

  private init(_ initial: Stored, element: @escaping @Sendable (Stored) -> Element?) {
    storage = OSAllocatedUnfairLock(initialState: State(value: initial))
    self.element = element
  }

  convenience init(_ initial: Stored) where Stored == Element {
    self.init(initial) { .some($0) }
  }

  convenience init(_ initial: Stored) where Stored == Element? {
    self.init(initial) { $0 }
  }

  deinit {
    let listeners = storage.withLock { $0.listeners }
    for listener in listeners.values { listener.finish() }
  }

  var raw: Stored { current }
  var current: Stored { storage.withLock { $0.value } }

  @MainActor var observable: Stored {
    let (value, display) = storage.withLock { state in
      let display = state.display ?? Display()
      if state.display == nil { state.display = display }
      // A queued invalidation still covers this read. Otherwise arm the
      // next update and sample its predecessor in the same critical section.
      if state.refresh == .idle { state.refresh = .armed }
      return (state.value, display)
    }
    // Register outside the lock. The queued refresh also runs on MainActor,
    // so it cannot interrupt this synchronous read.
    _ = display.revision
    return value
  }

  var stream: StreamOf<Element> {
    StreamOf { [weak self] listener in
      guard let self else {
        listener.finish()
        return
      }
      let id = UUID()
      listener.onTermination = { [weak self] _ in
        self?.storage.withLock { $0.listeners[id] = nil }
      }
      storage.withLock { state in
        // The iterator cannot be used until the builder returns. Register and
        // seed in one critical section so updates never overtake the replay.
        if let initial = element(state.value) { listener.yield(initial) }
        state.listeners[id] = listener
      }
    }
  }

  func update(_ value: Stored) {
    let (previous, listeners, display) = storage.withLock { state in
      let previous = state.value
      state.value = value
      let display = state.refresh == .armed ? state.display : nil
      if display != nil { state.refresh = .pending }
      return (previous, state.listeners, display)
    }
    // A user-supplied error can read this state from its deinitializer.
    // Release the old payload after publishing, outside the nonrecursive lock.
    defer { withExtendedLifetime(previous) {} }
    if !listeners.isEmpty, let element = element(value) {
      for listener in listeners.values { listener.yield(element) }
    }
    if let display {
      Task { @MainActor [weak self] in
        guard let self else { return }
        // An onChange handler can re-read synchronously. Reset first and
        // never call user code while holding the storage lock.
        storage.withLock { $0.refresh = .idle }
        display.revision &+= 1
      }
    }
  }
}
