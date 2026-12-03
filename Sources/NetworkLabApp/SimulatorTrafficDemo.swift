import Foundation
import NetworkCore

struct IOSDemoSimulator: Decodable, Identifiable, Sendable {
    let name: String
    let udid: UUID
    let state: String
    let isAvailable: Bool

    var id: UUID { udid }
}

final class SimulatorTrafficDemo: @unchecked Sendable {
    let origin: ProxyOrigin
    let proxy: DevelopmentProxy
    private let fixture: Process
    private let directory: URL
    private let device: IOSDemoSimulator
    private let stopLock = NSLock()
    private var stopped = false

    private struct Devices: Decodable {
        let devices: [String: [IOSDemoSimulator]]
    }

    private struct FixtureInfo: Decodable {
        let origin: String
        let password: String
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    private static let bundleID = "dev.networklab.trafficplayground"

    static func bootedSimulators() throws -> [IOSDemoSimulator] {
        let result = try xcode(["simctl", "list", "devices", "booted", "--json"],
                               timeout: 15, failure: "Couldn’t list iOS simulators. Open Simulator from Xcode and try again.")
        return try JSONDecoder().decode(Devices.self, from: result).devices
            .filter { $0.key.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-") }
            .values.flatMap { $0 }.filter { $0.state == "Booted" && $0.isAvailable }
            .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
    }

    init(device: IOSDemoSimulator) throws {
        self.device = device
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/TrafficPlayground")
        let project = example.appendingPathComponent("TrafficPlayground.xcodeproj")
        let script = example.appendingPathComponent("fixture.py")
        let files = FileManager.default
        guard files.fileExists(atPath: project.path), files.fileExists(atPath: script.path) else {
            throw Failure("TrafficPlayground is missing. Build Network Lab from a checkout containing Examples/TrafficPlayground.")
        }
        let directory = files.temporaryDirectory.appendingPathComponent("network-lab-ios-\(UUID().uuidString)")
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        self.directory = directory

        let fixture = Process()
        self.fixture = fixture
        var proxyToStop: DevelopmentProxy?
        do {
            let derivedData = directory.appendingPathComponent("build")
            _ = try Self.xcode(["xcodebuild", "-quiet", "-project", project.path, "-scheme", "TrafficPlayground",
                                "-configuration", "Debug", "-destination", "generic/platform=iOS Simulator",
                                "-derivedDataPath", derivedData.path, "CODE_SIGNING_ALLOWED=NO"],
                               timeout: 180, failure: "Xcode couldn’t build TrafficPlayground.")
            let app = derivedData.appendingPathComponent("Build/Products/Debug-iphonesimulator/TrafficPlayground.app")
            _ = try Self.xcode(["simctl", "install", device.id.uuidString, app.path],
                               timeout: 30, failure: "Couldn’t install TrafficPlayground on \(device.name).")
            try files.removeItem(at: derivedData)

            fixture.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            fixture.arguments = [script.path, "--session-dir", directory.path]
            fixture.standardInput = FileHandle.nullDevice
            fixture.standardOutput = FileHandle.nullDevice
            fixture.standardError = FileHandle.nullDevice
            try fixture.run()

            let ready = directory.appendingPathComponent("ready.json")
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while !files.fileExists(atPath: ready.path), fixture.isRunning, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard fixture.isRunning, files.fileExists(atPath: ready.path) else {
                throw Failure("Couldn’t start the local HTTPS fixture. Check that Python 3 and OpenSSL are available.")
            }

            let info = try JSONDecoder().decode(FixtureInfo.self, from: Data(contentsOf: ready))
            let origin = try ProxyOrigin(info.origin)
            guard origin.host == "localhost", origin.scheme == "https" else {
                throw Failure("The HTTPS demo requires a localhost origin.")
            }
            self.origin = origin
            let identity = directory.appendingPathComponent("proxy/leaf.p12")
            let upstreamCA = directory.appendingPathComponent("upstream/ca.pem")
            let tls = ProxyTLSConfiguration(identity: try Data(contentsOf: identity), password: info.password,
                                            upstreamCAFile: upstreamCA.path)
            let proxy = try DevelopmentProxy(origins: [origin], tls: [origin: tls], capturePreviews: true)
            self.proxy = proxy
            proxyToStop = proxy
            let clientCA = try Data(contentsOf: directory.appendingPathComponent("proxy/ca.der"))
            let directCA = try Data(contentsOf: directory.appendingPathComponent("upstream/ca.der"))
            _ = try Self.xcode(["simctl", "launch", "--terminate-running-process", device.id.uuidString, Self.bundleID],
                               childEnvironment: [
                                "PLAYGROUND_ORIGIN": origin.description,
                                "PLAYGROUND_PROXY_PORT": String(proxy.port),
                                "PLAYGROUND_PROXY_PASSWORD": proxy.password,
                                "PLAYGROUND_TEST_CA": clientCA.base64EncodedString(),
                                "PLAYGROUND_DIRECT_CA": directCA.base64EncodedString()
                               ], timeout: 30, failure: "Couldn’t launch TrafficPlayground on \(device.name).")
        } catch {
            proxyToStop?.stop()
            if fixture.isRunning { fixture.terminate(); fixture.waitUntilExit() }
            try? files.removeItem(at: directory)
            throw error
        }
    }

    deinit { stop() }

    func stop() {
        let shouldStop = stopLock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        proxy.stop()
        if fixture.isRunning {
            fixture.terminate()
            fixture.waitUntilExit()
        }
        _ = try? Self.xcode(["simctl", "terminate", device.id.uuidString, Self.bundleID], timeout: 3,
                           failure: "Couldn’t close TrafficPlayground.")
        try? FileManager.default.removeItem(at: directory)
    }

    private static func xcode(
        _ arguments: [String], childEnvironment: [String: String] = [:], timeout: Int, failure: String
    ) throws -> Data {
        var environment = MobileTargets.xcodeEnvironment(ProcessInfo.processInfo.environment)
            .filter { !$0.key.hasPrefix("SIMCTL_CHILD_") }
        for (key, value) in childEnvironment { environment["SIMCTL_CHILD_" + key] = value }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-xcode-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Failure("Couldn’t create a temporary file for Xcode.")
        }
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            if process.isRunning { process.terminate() }
            throw Failure(failure + " Xcode timed out.")
        }
        guard process.terminationStatus == 0 else { throw Failure(failure) }
        return try Data(contentsOf: output)
    }
}
