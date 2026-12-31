// swift-tools-version: 5.10
import PackageDescription

// NetfixCLIKit: the `netfix` command line's report format, files, commands and help, shared by every OS.
// NetfixWindows + netfix-windows: the Windows `netfix` (netfix.exe). Foundation only too, so its parsers are tested on
// macOS; the .exe itself is built on Windows (Windows/scripts/build.ps1, or the Windows workflow on GitHub).
// Netfix: the macOS app; its binary also runs the `netfix` command line (see `NetfixLauncher`).
var targets: [Target] = [
    .target(name: "NetfixCLIKit", path: "CLI/Sources/NetfixCLIKit"),
    .target(name: "NetfixWindows", dependencies: ["NetfixCLIKit"], path: "Windows/Sources/NetfixWindows"),
    .executableTarget(name: "netfix-windows", dependencies: ["NetfixCLIKit", "NetfixWindows"], path: "Windows/Sources/NetfixWindowsMain"),
    .testTarget(name: "NetfixWindowsTests", dependencies: ["NetfixCLIKit", "NetfixWindows"], path: "Windows/Tests/NetfixWindowsTests"),
    .testTarget(name: "NetfixCLITests", dependencies: ["NetfixCLIKit"], path: "CLI/Tests/NetfixCLITests"),
]
var products: [Product] = [
    .executable(name: "netfix-windows", targets: ["netfix-windows"]),
]

#if os(macOS)
targets += [
    .executableTarget(name: "Netfix", dependencies: ["NetfixCLIKit"], path: "macOS/Sources/Netfix"),
    .testTarget(name: "NetfixTests", dependencies: ["Netfix"], path: "macOS/Tests/NetfixTests"),
]
products.append(.executable(name: "Netfix", targets: ["Netfix"]))
#endif

let package = Package(
    name: "Netfix",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
