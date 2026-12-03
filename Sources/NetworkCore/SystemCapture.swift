#if os(macOS)
import Darwin
import Foundation
import Security
import SystemConfiguration

public enum SystemCaptureError: LocalizedError {
    case noNetworkService
    case existingProxy
    case recoveryRequired
    case inUse
    case authorization(OSStatus)
    case configuration(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .noNetworkService: "No active macOS network service supports proxy configuration."
        case .existingProxy: "An active network service already has a proxy or automatic discovery configured."
        case .recoveryRequired: "Restore the interrupted capture before starting another."
        case .inUse: "Another Network Lab instance is using macOS capture."
        case .authorization(let status): "macOS did not authorize proxy configuration (\(status))."
        case .configuration(let operation, let status): "Could not \(operation) (\(status))."
        }
    }

    static func system(_ operation: String) -> Self { .configuration(operation, SCError()) }
}

enum SystemCaptureRoute {
    static let localName = #"(^localhost$|\.(localhost|local)$)"#
    static let localIPv4 = #"^(127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)"#
    static let excludedIPv4 = #"^(0\.|169\.254\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)"#
    static let unqualifiedName = #"(^[^.]+$|\.(internal|localdomain|test|invalid)$)"#

    enum Destination {
        case local, publicWeb
    }

    static func destination(for host: String) -> Destination? {
        if host.hasPrefix("[") {
            if host == "[::1]" || host.hasPrefix("[fc") || host.hasPrefix("[fd") { return .local }
            return host.range(of: #"^\[[23]"#, options: .regularExpression) == nil ? nil : .publicWeb
        }
        if host.range(of: localName, options: .regularExpression) != nil { return .local }
        if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            if host.range(of: excludedIPv4, options: .regularExpression) != nil { return nil }
            return host.range(of: localIPv4, options: .regularExpression) == nil ? .publicWeb : .local
        }
        return host.range(of: unqualifiedName, options: .regularExpression) == nil ? .publicWeb : nil
    }
}

enum CapturePAC {
    static func script(origins: Set<ProxyOrigin>, proxyPort: UInt16, capturesPublicTraffic: Bool = false,
                       allowDirectFallback: Bool = true) -> String {
        let authorities = origins.sorted { $0.description < $1.description }.flatMap { origin in
            let defaultPort = origin.scheme == "https" ? 443 : 80
            return origin.port == defaultPort ? [origin.description, "\(origin.scheme)://\(origin.host)"] : [origin.description]
        }
        let cases = authorities.map { "    case \"\($0)\":" }.joined(separator: "\n")
        let route = "PROXY 127.0.0.1:\(proxyPort)" + (allowDirectFallback ? "; DIRECT" : "")
        let fallback: String
        if capturesPublicTraffic {
            fallback = """
              var web = /^(http|https):\\/\\/(\\[[0-9a-f:.]+\\]|[a-z0-9.-]+)(?::([0-9]+))?$/i.exec(match[0]);
              if (!web) return "DIRECT";
              var host = web[2].toLowerCase();
              if (host.charAt(0) === "[") {
                return /^\\[(::1\\]|f[cd]|[23])/.test(host) ? "\(route)" : "DIRECT";
              }
              var localIP = /\(SystemCaptureRoute.localIPv4)/;
              var excludedIP = /\(SystemCaptureRoute.excludedIPv4)/;
              if (/^[0-9.]+$/.test(host)) return excludedIP.test(host) ? "DIRECT" : "\(route)";
              if (/\(SystemCaptureRoute.localName)/.test(host)) {
                if (typeof dnsResolve === "function" && excludedIP.test(dnsResolve(host))) return "DIRECT";
                return "\(route)";
              }
              if (/\(SystemCaptureRoute.unqualifiedName)/.test(host)) return "DIRECT";
              if (typeof dnsResolve === "function") {
                var ip = dnsResolve(host);
                if (ip && (localIP.test(ip) || excludedIP.test(ip))) return "DIRECT";
              }
              return "\(route)";
            """
        } else {
            fallback = "  return \"DIRECT\";"
        }
        let scoped = cases.isEmpty ? "" : """
          switch (match[0].toLowerCase()) {
        \(cases)
              return "\(route)";
          }
        """
        return """
        function FindProxyForURL(url, host) {
          var match = /^https?:\\/\\/[^\\/?#]+/i.exec(url);
          if (!match) return "DIRECT";
        \(scoped)
        \(fallback)
        }
        """
    }
}

struct ProxyPreferenceChange: Codable {
    static let enabled = kSCPropNetProxiesProxyAutoConfigEnable as String
    static let url = kSCPropNetProxiesProxyAutoConfigURLString as String

    let serviceID: String
    let previous: Data

    init(serviceID: String, configuration: [String: Any]) throws {
        self.serviceID = serviceID
        let changedKeys = configuration.filter { $0.key == Self.enabled || $0.key == Self.url }
        previous = try PropertyListSerialization.data(fromPropertyList: changedKeys, format: .binary, options: 0)
    }

    static func hasEnabledProxy(_ configuration: [String: Any]) -> Bool {
        configuration.contains { key, value in
            if key.hasSuffix("Enable"), (value as? NSNumber)?.boolValue == true { return true }
            if let nested = value as? [String: Any] { return hasEnabledProxy(nested) }
            if let nested = value as? [[String: Any]] { return nested.contains(where: hasEnabledProxy) }
            return false
        }
    }

    static func installing(_ pacURL: String, into configuration: [String: Any]) -> [String: Any] {
        var result = configuration
        result[enabled] = 1
        result[url] = pacURL
        return result
    }

    func restoring(_ pacURL: String, in current: [String: Any]) throws -> [String: Any]? {
        guard current[Self.url] as? String == pacURL else { return nil }
        guard let original = try PropertyListSerialization.propertyList(from: previous, format: nil) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var restored = current
        restored[Self.url] = original[Self.url]
        if (current[Self.enabled] as? NSNumber)?.intValue == 1 {
            restored[Self.enabled] = original[Self.enabled]
        }
        return restored
    }
}

private struct SystemCaptureJournal: Codable {
    let pacURL: String
    let changes: [ProxyPreferenceChange]
}

private final class CaptureStateFile {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Network Lab", isDirectory: true)
    static let journal = directory.appendingPathComponent("system-capture.plist")

    private let lockFD: Int32

    init() throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(Self.directory.appendingPathComponent("system-capture.lock").path,
                      O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw SystemCaptureError.inUse
        }
        lockFD = fd
    }

    deinit { close(lockFD) }

    func write(_ journal: SystemCaptureJournal) throws {
        try PropertyListEncoder().encode(journal).write(to: Self.journal, options: .atomic)
    }

    func read() throws -> SystemCaptureJournal {
        let data = try Data(contentsOf: Self.journal)
        return try PropertyListDecoder().decode(SystemCaptureJournal.self, from: data)
    }

    func remove() throws { try FileManager.default.removeItem(at: Self.journal) }
}

private final class MacProxyPreferences {
    private let authorization: AuthorizationRef
    private let preferences: SCPreferences

    init() throws {
        var authorization: AuthorizationRef?
        let status = AuthorizationCreate(nil, nil, [], &authorization)
        guard status == errAuthorizationSuccess, let authorization else {
            throw SystemCaptureError.authorization(status)
        }
        guard let preferences = SCPreferencesCreateWithAuthorization(nil, "Network Lab" as CFString, nil, authorization) else {
            AuthorizationFree(authorization, [])
            throw SystemCaptureError.system("open macOS network settings")
        }
        self.authorization = authorization
        self.preferences = preferences
    }

    deinit { AuthorizationFree(authorization, []) }

    func install(pacURL: String, stateFile: CaptureStateFile) throws -> Set<String> {
        try locked {
            guard let live = SCDynamicStoreCopyProxies(nil) as? [String: Any] else {
                throw SystemCaptureError.system("read active macOS proxy settings")
            }
            guard !ProxyPreferenceChange.hasEnabledProxy(live) else { throw SystemCaptureError.existingProxy }
            let ids = Self.activeServiceIDs()
            guard !ids.isEmpty else { throw SystemCaptureError.noNetworkService }
            let services = try ids.sorted().map { id in
                guard let service = SCNetworkServiceCopy(preferences, id as CFString), SCNetworkServiceGetEnabled(service),
                      let networkProtocol = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
                      SCNetworkProtocolGetEnabled(networkProtocol) else {
                    throw SystemCaptureError.noNetworkService
                }
                let current = configuration(of: networkProtocol)
                guard !ProxyPreferenceChange.hasEnabledProxy(current) else { throw SystemCaptureError.existingProxy }
                return (networkProtocol, current, try ProxyPreferenceChange(serviceID: id, configuration: current))
            }
            let record = SystemCaptureJournal(pacURL: pacURL, changes: services.map { $0.2 })
            try stateFile.write(record)
            for (networkProtocol, current, _) in services {
                try set(ProxyPreferenceChange.installing(pacURL, into: current), on: networkProtocol)
            }
            try commitAndApply()
            return ids
        }
    }

    static func activeServiceIDs() -> Set<String> {
        Set(["IPv4", "IPv6"].compactMap { family -> String? in
            let state = SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString)
            return (state as? [String: Any])?[kSCDynamicStorePropNetPrimaryService as String] as? String
        })
    }

    func restore(_ journal: SystemCaptureJournal) throws {
        try locked {
            for change in journal.changes {
                guard let networkProtocol = proxyProtocol(for: change.serviceID),
                      let restored = try change.restoring(journal.pacURL, in: configuration(of: networkProtocol)) else {
                    continue
                }
                try set(restored, on: networkProtocol)
            }
            // Apply even after a previous restore committed but could not apply.
            try commitAndApply()
        }
    }

    private func locked<Result>(_ body: () throws -> Result) throws -> Result {
        guard SCPreferencesLock(preferences, false) else {
            throw SystemCaptureError.system("lock macOS network settings")
        }
        defer {
            SCPreferencesUnlock(preferences)
            SCPreferencesSynchronize(preferences)
        }
        return try body()
    }

    private func proxyProtocol(for id: String) -> SCNetworkProtocol? {
        guard let service = SCNetworkServiceCopy(preferences, id as CFString) else { return nil }
        return SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
    }

    private func configuration(of networkProtocol: SCNetworkProtocol) -> [String: Any] {
        SCNetworkProtocolGetConfiguration(networkProtocol) as? [String: Any] ?? [:]
    }

    private func set(_ values: [String: Any], on networkProtocol: SCNetworkProtocol) throws {
        guard SCNetworkProtocolSetConfiguration(networkProtocol, values as CFDictionary) else {
            throw SystemCaptureError.system("update macOS proxy settings")
        }
    }

    private func commitAndApply() throws {
        guard SCPreferencesCommitChanges(preferences) else { throw SystemCaptureError.system("save macOS proxy settings") }
        guard SCPreferencesApplyChanges(preferences) else { throw SystemCaptureError.system("apply macOS proxy settings") }
    }
}

@MainActor
public final class SystemCapture {
    public let proxy: DevelopmentProxy
    private let pac: LocalListener
    private let pacContent: Locked<Data>
    private let serviceIDs: Set<String>
    private let preferences: MacProxyPreferences
    private let stateFile: CaptureStateFile
    private var stopped = false
    public private(set) var stopping = false

    public var networkChanged: Bool { serviceIDs != MacProxyPreferences.activeServiceIDs() }

    public static var needsRecovery: Bool { FileManager.default.fileExists(atPath: CaptureStateFile.journal.path) }

    public init(origins: Set<ProxyOrigin> = [], tls: [ProxyOrigin: ProxyTLSConfiguration] = [:],
                capturePreviews: Bool = false, capturesPublicTraffic: Bool = false, warpPort: UInt16 = 0) throws {
        let stateFile = try CaptureStateFile()
        guard !Self.needsRecovery else { throw SystemCaptureError.recoveryRequired }
        let preferences = try MacProxyPreferences()
        let proxy = try DevelopmentProxy(origins: origins, tls: tls,
                                         capturePreviews: capturePreviews, requiresPassword: false,
                                         capturesPublicTraffic: capturesPublicTraffic, warpPort: warpPort)
        let path = "/\(UUID().uuidString)/proxy.pac"
        let script = Locked(Data(CapturePAC.script(origins: origins, proxyPort: proxy.port,
                                                   capturesPublicTraffic: capturesPublicTraffic, allowDirectFallback: warpPort == 0).utf8))
        let pac = try LocalListener(concurrency: 2, timeout: 1_500) { socket, deadline in
            let channel = ProxyChannel(socket: socket, deadline: deadline)
            guard let request = try? channel.readRequest(), request.method == "GET", request.target == path,
                  request.body.isEmpty else { return }
            let response = ProxyResponse(status: 200, headers: [
                ProxyHeader(name: "content-type", value: "application/x-ns-proxy-autoconfig"),
                ProxyHeader(name: "cache-control", value: "no-store")
            ], body: script.withValue { $0 })
            _ = channel.send(response.wire(method: request.method))
        }

        do {
            serviceIDs = try preferences.install(pacURL: "http://127.0.0.1:\(pac.port)\(path)", stateFile: stateFile)
        } catch {
            if Self.needsRecovery {
                do {
                    try preferences.restore(stateFile.read())
                    try stateFile.remove()
                } catch {
                    throw SystemCaptureError.recoveryRequired
                }
            }
            throw error
        }

        self.proxy = proxy
        self.pac = pac
        self.pacContent = script
        self.preferences = preferences
        self.stateFile = stateFile
    }

    public func restore() throws {
        guard !stopped else { return }
        if !stopping {
            stopping = true
            proxy.setRecording(false)
            pacContent.withValue { $0 = Data("function FindProxyForURL(url, host) { return \"DIRECT\"; }".utf8) }
        }
        try preferences.restore(stateFile.read())
        try stateFile.remove()
        stopped = true
        pac.stop()
        let proxy = self.proxy
        Task.detached { proxy.stop() }
    }

    public static func recover() throws {
        let stateFile = try CaptureStateFile()
        guard needsRecovery else { return }
        try MacProxyPreferences().restore(stateFile.read())
        try stateFile.remove()
    }
}
#endif
