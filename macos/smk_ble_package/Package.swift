// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "smk_ble_package",
    platforms: [.macOS(.v10_15)],
    products: [.library(name: "smk-ble-package", targets: ["smk_ble_package"])],
    dependencies: [.package(name: "FlutterFramework", path: "../FlutterFramework")],
    targets: [
        .target(
            name: "smk_ble_package",
            dependencies: [.product(name: "FlutterFramework", package: "FlutterFramework")]
        )
    ]
)
