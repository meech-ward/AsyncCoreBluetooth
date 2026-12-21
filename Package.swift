// swift-tools-version: 6.4

import PackageDescription

let warnings: [SwiftSetting] =
  Context.environment["ASYNC_CORE_BLUETOOTH_STRICT"] == "1" ? [.treatAllWarnings(as: .error)] : []
let settings: [SwiftSetting] =
  [
    .enableUpcomingFeature("ApproachableConcurrency"), .enableUpcomingFeature("MemberImportVisibility"),
  ] + warnings

let package = Package(
  name: "AsyncCoreBluetooth",
  platforms: [
    .iOS(.v18),
    .macOS(.v15),
    .watchOS(.v11),
    .tvOS(.v18),
    .visionOS(.v2),
  ],
  products: [
    .library(
      name: "AsyncCoreBluetooth",
      targets: ["AsyncCoreBluetooth"]
    ),
    .library(
      name: "AsyncCoreBluetoothInterop",
      targets: ["AsyncCoreBluetoothInterop"]
    ),
  ],
  dependencies: [
    .package(url: "https://github.com/meech-ward/AsyncObservable.git", from: "2.0.0"),
    .package(url: "https://github.com/apple/swift-collections.git", from: "1.1.4"),
  ],
  targets: [
    .target(
      name: "AsyncCoreBluetooth",
      dependencies: [
        .product(name: "AsyncEvents", package: "AsyncObservable"),
        .product(name: "AsyncObservable", package: "AsyncObservable"),
        .product(name: "DequeModule", package: "swift-collections"),
      ],
      swiftSettings: settings
    ),
    .target(
      name: "AsyncCoreBluetoothInterop",
      dependencies: ["AsyncCoreBluetooth"],
      swiftSettings: settings
    ),
    .testTarget(
      name: "NativeQueueTests",
      dependencies: ["AsyncCoreBluetooth"],
      swiftSettings: settings
    ),
  ]
)
