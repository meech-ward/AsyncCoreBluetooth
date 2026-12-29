import AsyncCoreBluetooth
import AsyncObservable
import SwiftUI

@MainActor
struct SignalView: View {
  let device: Peripheral

  var body: some View {
    VStack {
      Text(device.name.observable ?? device.identifier.uuidString)
      Text(device.connectionState.observable.description)
    }
  }
}
