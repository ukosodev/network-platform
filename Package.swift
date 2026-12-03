// swift-tools-version: 6.0

import PackageDescription

var products: [Product] = [.executable(name: "network-lab", targets: ["NetworkLabCLI"])]
var coreDependencies: [Target.Dependency] = ["LoopbackSockets"]
var testDependencies: [Target.Dependency] = ["NetworkCore"]
var targets: [Target] = [
    .target(name: "LoopbackSockets"),
    .executableTarget(name: "NetworkLabCLI", dependencies: ["NetworkCore"])
]

#if os(macOS)
targets.append(.target(
    name: "ProxyTransport", dependencies: ["LoopbackSockets"],
    linkerSettings: [.linkedFramework("Security"), .linkedLibrary("curl")]
))
targets.append(.target(name: "BrowserPipe"))
coreDependencies += ["ProxyTransport", "BrowserPipe"]
testDependencies += ["LoopbackSockets", "ProxyTransport"]
products.append(.executable(name: "NetworkLabApp", targets: ["NetworkLabApp"]))
targets.append(.executableTarget(name: "NetworkLabApp", dependencies: ["NetworkCore"]))
#endif

targets.append(.target(name: "NetworkCore", dependencies: coreDependencies))
targets.append(.testTarget(name: "NetworkCoreTests", dependencies: testDependencies))

let package = Package(
    name: "NetworkPlatform",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
