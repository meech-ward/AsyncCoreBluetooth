# Bluetooth examples

Start with [HeartRate.swift](HeartRate.swift) for a recorder and a chart that share notifications. Use [Launch.swift](Launch.swift) if iOS relaunches an app with a known subscription.

## Run on a Mac

With Xcode selected and package dependencies available, run `Examples/macos.sh` from the repository root. It prints the paths to both programs. Launching either may ask for Bluetooth access.

- [PulseJournal](Workout/) displays heart rate while you record a workout. Use a monitor advertising the Heart Rate Service.
- [TemperatureLog](TemperatureLog/) writes temperature readings to CSV. For an Environmental Sensing device already known to this Mac, run `temperature-log <peripheral-uuid> 100 > room.csv` using the printed executable path and your device’s identifier. It listens to Temperature (`0x2A6E`) on service `0x181A`. A recording can have gaps during a disconnect.

The [Nearby app](https://github.com/meech-ward/AsyncCoreBluetoothExample/tree/release/2.x) shows how several windows can share one device. Its board uses a separate LED service.

## Check the build

From the repository root, use `swift test` for the native tests and `swift build --package-path Examples` for the sample programs. [Client.swift](Client.swift) and [Inspector.swift](Inspector.swift) show individual calls. SwiftPM builds the two programs above. The standalone Swift files in this folder are separate examples.
