// swift-tools-version: 6.4
import Foundation
import PackageDescription

// Embed the purpose string in the standalone macOS command. The library
// has no linker flags and cannot decide the host application's permission copy.
let loggerInfo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .appendingPathComponent("Metadata/TemperatureLog.plist").path

let warnings: [SwiftSetting] =
  Context.environment["ASYNC_CORE_BLUETOOTH_STRICT"] == "1" ? [.treatAllWarnings(as: .error)] : []
let settings: [SwiftSetting] =
  [
    .enableUpcomingFeature("ApproachableConcurrency"), .enableUpcomingFeature("MemberImportVisibility"),
  ] + warnings

let package = Package(
  name: "BluetoothExamples",
  platforms: [.macOS(.v15), .iOS(.v18)],
  products: [
    .executable(name: "temperature-log", targets: ["TemperatureLog"]),
    .executable(name: "PulseJournal", targets: ["Workout"]),
  ],
  dependencies: [.package(name: "AsyncCoreBluetooth", path: "..")],
  targets: [
    // Type-checks the single-file examples that the README links to.
    .target(
      name: "Snippets",
      dependencies: ["AsyncCoreBluetooth"],
      path: ".",
      exclude: ["README.md", "TemperatureLog", "Workout", "Metadata", "macos.sh"],
      sources: ["Client.swift", "HeartRate.swift", "Inspector.swift", "Launch.swift"],
      swiftSettings: settings
    ),
    .executableTarget(
      name: "TemperatureLog",
      dependencies: ["AsyncCoreBluetooth"],
      path: "TemperatureLog",
      swiftSettings: settings,
      linkerSettings: [
        .unsafeFlags(
          [
            "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
            "-Xlinker", loggerInfo,
          ],
          .when(platforms: [.macOS])
        )
      ]
    ),
    .executableTarget(
      name: "Workout",
      dependencies: ["AsyncCoreBluetooth"],
      path: "Workout",
      swiftSettings: settings + [.defaultIsolation(MainActor.self)],
      linkerSettings: [
        .unsafeFlags(
          ["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"],
          .when(platforms: [.macOS])
        )
      ]
    ),
  ]
)
