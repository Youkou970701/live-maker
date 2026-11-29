// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "LiveCore", platforms: [.macOS(.v14), .iOS("26.0")], products: [.library(name: "LiveCore", targets: ["LiveCore"]), .executable(name: "livemake", targets: ["livemake"])], targets: [.target(name: "LiveCore"), .executableTarget(name: "livemake", dependencies: ["LiveCore"]), .testTarget(name: "LiveCoreTests", dependencies: ["LiveCore"])], swiftLanguageModes: [.v5])
