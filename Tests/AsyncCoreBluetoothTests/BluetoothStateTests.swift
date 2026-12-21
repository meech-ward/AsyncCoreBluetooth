import Foundation
import Observation
import Testing

@testable import AsyncCoreBluetooth

extension BluetoothTests {
  @Suite struct BluetoothStateTests {
    @Test("Optional state replays absence, while readings wait for a value")
    func optionalReplay() async {
      let state = BluetoothState<Int?>(nil)
      let reading = BluetoothReading<Int>(nil)
      var states = state.stream.makeAsyncIterator()
      var values = reading.stream.makeAsyncIterator()
      state.update(3)
      state.update(nil)
      reading.update(4)
      reading.update(nil)
      reading.update(4)
      #expect(await states.next() == .some(nil))
      #expect(await states.next() == .some(3))
      #expect(await states.next() == .some(nil))
      #expect(await values.next() == 4)
      #expect(await values.next() == 4)
      #expect(state.current == nil)
      #expect(reading.raw == 4)
    }

    @Test("Releasing an error may read back the state that replaced it")
    func reentrantCleanup() async {
      final class Watcher: Error {
        let onRelease: @Sendable () -> Void
        init(_ onRelease: @escaping @Sendable () -> Void) { self.onRelease = onRelease }
        deinit { onRelease() }
      }
      let state = BluetoothState<Error?>(nil)
      let released = AsyncStream<Bool>.makeStream()
      state.update(
        Watcher { [weak state] in
          released.continuation.yield(state != nil && state?.current == nil)
          released.continuation.finish()
        }
      )
      state.update(nil)
      var iterator = released.stream.makeAsyncIterator()
      #expect(await iterator.next() == true)
      withExtendedLifetime(state) {}
    }

    @Test("Ignoring a stream releases its buffered values without creating an iterator")
    func ignoredStreams() {
      final class Witness: Sendable {}
      let state = BluetoothState<Witness?>(nil)
      weak var witness: Witness?
      do {
        let value = Witness()
        witness = value
        state.update(value)
        _ = state.stream
      }
      state.update(nil)
      #expect(witness == nil)
      withExtendedLifetime(state) {}
    }

    @Test("A stream drains its accepted prefix when its owner goes away")
    func endOfState() async {
      var owner: BluetoothState<Int>? = BluetoothState(1)
      var iterator = owner!.stream.makeAsyncIterator()
      owner?.update(2)
      owner = nil
      #expect(await iterator.next() == 1)
      #expect(await iterator.next() == 2)
      #expect(await iterator.next() == nil)
    }

    @Test("A racing subscription gets exactly one replay and every subsequent update")
    func replayWhileWriting() async {
      let state = BluetoothState(0)
      await withTaskGroup(of: Void.self) { group in
        for _ in 0..<32 {
          group.addTask {
            var reader = state.stream.makeAsyncIterator()
            guard var previous = await reader.next() else {
              Issue.record("Missing replay")
              return
            }
            while previous < 500 {
              guard let next = await reader.next() else {
                Issue.record("Early termination")
                return
              }
              guard next == previous + 1 else {
                Issue.record("Expected \(previous + 1), received \(next)")
                return
              }
              previous = next
            }
          }
        }
        for i in 1...500 { state.update(i) }
      }
    }

    @Test("A display read sees committed data before the main actor can refresh")
    @MainActor func currentDuringBurst() {
      let reading = BluetoothReading<Int>(nil)
      #expect(reading.observable == nil)
      reading.update(17)
      #expect(reading.observable == 17)
      reading.update(nil)
      #expect(reading.observable == nil)
      reading.update(19)
      #expect(reading.observable == reading.current)
    }

    @Test("Reading the display does not keep a second copy of a retired payload")
    @MainActor func releasedDisplayPayload() {
      final class Payload: Sendable {}
      let state = BluetoothState<Payload?>(Payload())
      weak var retired: Payload?
      retired = state.observable
      #expect(retired != nil)
      state.update(nil)
      #expect(retired == nil)
      withExtendedLifetime(state) {}
    }

    @Test("An observation callback can synchronously register for the next update")
    @MainActor func rearmDuringInvalidation() async {
      let state = BluetoothState(0)
      let events = AsyncStream<Int>.makeStream()
      let initial = withObservationTracking {
        state.observable
      } onChange: {
        MainActor.assumeIsolated {
          let current = withObservationTracking {
            state.observable
          } onChange: {
            MainActor.assumeIsolated {
              events.continuation.yield(state.observable)
              events.continuation.finish()
            }
          }
          events.continuation.yield(current)
        }
      }
      #expect(initial == 0)
      var iterator = events.stream.makeAsyncIterator()
      state.update(1)
      #expect(await iterator.next() == 1)
      state.update(2)
      #expect(await iterator.next() == 2)
    }

    @Test("Native observation refreshes on the main actor and coalesces a busy UI")
    @MainActor func nativeObservation() async {
      let state = BluetoothState(0)
      let signal = AsyncStream<Bool>.makeStream()
      withObservationTracking {
        #expect(state.observable == 0)
      } onChange: {
        signal.continuation.yield(Thread.isMainThread)
        signal.continuation.finish()
      }
      var iterator = signal.stream.makeAsyncIterator()
      for i in 1...500 { state.update(i) }
      #expect(state.current == 500)
      #expect(await iterator.next() == true)
      #expect(state.observable == 500)
      weak var witness: BluetoothState<Int>?
      do {
        let temporary = BluetoothState(1)
        witness = temporary
        _ = temporary.observable
        temporary.update(2)
      }
      #expect(witness == nil)
    }
  }
}
