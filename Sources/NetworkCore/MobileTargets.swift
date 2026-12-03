#if os(macOS)
import Darwin
import Foundation
import Security

public struct MobileTarget: Identifiable, Sendable {
    public enum Kind: String, Sendable {
        case simulator = "iOS Simulator"
        case appleDevice = "iOS device"
        case emulator = "Android Emulator"
        case androidDevice = "Android device"
    }

    public var id: String { kind.rawValue + ":" + identifier }
    public let name: String
    public let identifier: String
    public let kind: Kind
    public let state: String
    public let ready: Bool

    public var canOpenLink: Bool { ready && (kind == .simulator || kind == .emulator) }
}

public enum MobileTargets {
    public struct Discovery: Sendable {
        public let targets: [MobileTarget]
        public let messages: [String]
    }

    private struct SimulatorList: Decodable {
        let devices: [String: [Simulator]]

        struct Simulator: Decodable {
            let name: String
            let udid: String
            let state: String
        }
    }

    private struct AppleDevice: Decodable {
        var name: String?
        var identifier: String?
        var platform: String?
        var simulator: Bool?
        var available: Bool?
    }

    public static func discover() -> Discovery {
        var targets: [MobileTarget] = []
        var messages: [String] = []
        do {
            let listing = try runXcode(["simctl", "list", "devices", "available", "--json"])
            targets += try simulators(from: listing)
        } catch { messages.append("iOS Simulator discovery failed. Check Xcode and its installed runtimes.") }

        do {
            let listing = try runXcode(["xcdevice", "list", "--timeout", "2"])
            let devices = try JSONDecoder().decode([AppleDevice].self, from: listing)
            targets += devices.compactMap { device in
                guard device.platform == "com.apple.platform.iphoneos", device.simulator == false,
                      let name = device.name, let identifier = device.identifier else { return nil }
                let ready = device.available == true
                return MobileTarget(name: name, identifier: identifier, kind: .appleDevice,
                                    state: ready ? "Available" : "Unavailable", ready: ready)
            }
        } catch { messages.append("Connected iOS device discovery failed.") }

        if let adb = androidBridge {
            do {
                targets += androidDevices(from: String(decoding: try run(adb, ["devices", "-l"]), as: UTF8.self))
            } catch { messages.append("Android device discovery failed. Check Android SDK Platform-Tools.") }
        } else {
            messages.append("Android SDK Platform-Tools were not found in the default SDK or ANDROID_HOME.")
        }

        return Discovery(targets: targets.sorted { ($0.kind.rawValue, $0.name, $0.identifier) <
            ($1.kind.rawValue, $1.name, $1.identifier) }, messages: messages)
    }

    static func simulators(from data: Data) throws -> [MobileTarget] {
        let list = try JSONDecoder().decode(SimulatorList.self, from: data)
        return list.devices.filter { $0.key.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-") }
            .values.flatMap { $0 }.compactMap { device in
                guard UUID(uuidString: device.udid) != nil else { return nil }
                return MobileTarget(name: device.name, identifier: device.udid, kind: .simulator,
                                    state: device.state, ready: device.state == "Booted")
            }
    }

    static func androidDevices(from text: String) -> [MobileTarget] {
        guard let header = text.range(of: "List of devices attached") else { return [] }
        return text[header.upperBound...].split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0].range(of: #"^[a-zA-Z0-9._:\[\]-]{1,200}$"#,
                                                     options: .regularExpression) != nil,
                  ["device", "offline", "unauthorized", "recovery", "sideload", "bootloader"].contains(fields[1]) else {
                return nil
            }
            let identifier = String(fields[0])
            let name = fields.first { $0.hasPrefix("model:") }?.dropFirst("model:".count)
                .replacingOccurrences(of: "_", with: " ") ?? identifier
            let kind: MobileTarget.Kind = identifier.range(of: #"^emulator-[0-9]+$"#, options: .regularExpression) == nil
                ? .androidDevice : .emulator
            return MobileTarget(name: name, identifier: identifier, kind: kind, state: String(fields[1]),
                                ready: fields[1] == "device")
        }
    }

    public static func openLink(_ url: String, on target: MobileTarget) throws {
        guard target.canOpenLink else { throw ProxyError.invalidRule("Select a running simulator or emulator.") }
        let link = try validatedLink(url)
        do {
            if target.kind == .simulator {
                _ = try runXcode(["simctl", "openurl", target.identifier, link])
            } else if let adb = androidBridge {
                let command = "am start -W -a android.intent.action.VIEW -d " + shellQuote(link)
                let output = String(decoding: try run(adb, ["-s", target.identifier, "shell", command]), as: UTF8.self)
                guard !output.contains("Error:"), !output.contains("Status: timeout") else { throw ToolError.failed }
            } else {
                throw ToolError.failed
            }
        } catch {
            throw ProxyError.invalidRule("The selected simulator or emulator could not open this link.")
        }
    }

    public static func installInspectionCertificate(on target: MobileTarget) throws {
        guard target.kind == .simulator, target.ready, UUID(uuidString: target.identifier) != nil else {
            throw ProxyError.invalidRule("Select a booted iOS simulator.")
        }
        guard let authority = try InspectionAuthority.load(createIfNeeded: true) else {
            throw InspectionAuthority.Failure.untrusted
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-simulator-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let certificate = directory.appendingPathComponent("Network Lab CA.cer")
        try authority.certificate.write(to: certificate, options: .atomic)
        do {
            _ = try runXcode(["simctl", "keychain", target.identifier, "add-root-cert", certificate.path])
        } catch {
            throw ProxyError.invalidRule("Xcode could not install the certificate. Check that the selected simulator is still booted.")
        }
    }

    public static func simulatorCertificateCommand(certificate url: URL, target: MobileTarget) throws -> String {
        guard target.kind == .simulator, target.ready, UUID(uuidString: target.identifier) != nil else {
            throw ProxyError.invalidRule("Select a booted iOS simulator.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let bytes = try file.read(upToCount: 65_537) ?? Data()
        let prefix = "-----BEGIN CERTIFICATE-----"
        let suffix = "-----END CERTIFICATE-----"
        let der: Data
        if let text = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           text.hasPrefix(prefix), text.hasSuffix(suffix) {
            let body = text.dropFirst(prefix.count).dropLast(suffix.count).filter { !$0.isWhitespace }
            der = Data(base64Encoded: body) ?? Data()
        } else {
            der = bytes
        }
        guard bytes.count <= 65_536, SecCertificateCreateWithData(nil, der as CFData) != nil else {
            throw ProxyError.invalidRule("Choose a single public PEM or DER certificate.")
        }
        let developerDirectory = xcodeEnvironment(ProcessInfo.processInfo.environment)["DEVELOPER_DIR"]
        let prefixCommand = developerDirectory.map { "DEVELOPER_DIR=" + shellQuote($0) + " " } ?? ""
        return prefixCommand + "/usr/bin/xcrun simctl keychain \(target.identifier) add-root-cert \(shellQuote(url.path))"
    }

    static func validatedLink(_ url: String) throws -> String {
        guard url.utf8.count <= 4_096, url.utf8.allSatisfy({ (33...126).contains($0) }),
              let components = URLComponents(string: url), let scheme = components.scheme?.lowercased(),
              !["file", "javascript", "data", "intent", "content", "blob"].contains(scheme),
              components.user == nil, components.password == nil,
              !["https", "http"].contains(scheme) || components.host?.isEmpty == false else {
            throw ProxyError.invalidRule("Enter an HTTP, HTTPS, or app deep link without embedded credentials.")
        }
        return url
    }

    static func shellQuote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func xcodeEnvironment(_ environment: [String: String]) -> [String: String] {
        var resolved = environment
        let fallback = "/Applications/Xcode.app/Contents/Developer"
        if resolved["DEVELOPER_DIR"] == nil, FileManager.default.isExecutableFile(atPath: fallback + "/usr/bin/simctl") {
            resolved["DEVELOPER_DIR"] = fallback
        }
        return resolved
    }

    private static func runXcode(_ arguments: [String]) throws -> Data {
        try run(URL(fileURLWithPath: "/usr/bin/xcrun"), arguments,
                environment: xcodeEnvironment(ProcessInfo.processInfo.environment))
    }

    private static var androidBridge: URL? {
        let defaultSDK = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk")
        let locations = [ProcessInfo.processInfo.environment["ANDROID_HOME"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }, defaultSDK].compactMap { $0 }
        return locations.map { $0.appendingPathComponent("platform-tools/adb") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private enum ToolError: Error { case failed }

    // Use a private file for stdout so a subprocess cannot block on a full pipe.
    private static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil) throws -> Data {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent("network-lab-tools-\(UUID())")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: directory) }
        let output = directory.appendingPathComponent("output")
        guard fileManager.createFile(atPath: output.path, contents: nil) else { throw ToolError.failed }
        let stream = try FileHandle(forWritingTo: output)
        defer { try? stream.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = stream
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + .seconds(6)) == .success else {
            process.terminate()
            if finished.wait(timeout: .now() + .milliseconds(500)) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            throw ToolError.failed
        }
        guard process.terminationStatus == 0 else { throw ToolError.failed }
        let result = try FileHandle(forReadingFrom: output)
        defer { try? result.close() }
        let data = try result.read(upToCount: 1_048_577) ?? Data()
        guard data.count <= 1_048_576 else { throw ToolError.failed }
        return data
    }
}
#endif
