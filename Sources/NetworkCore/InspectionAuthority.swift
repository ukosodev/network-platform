#if os(macOS)
import Darwin
import Foundation
import Security

public struct InspectionAuthority: Sendable, Codable {
    private static let service = "dev.networkplatform.lab.https-inspection"
    private static let account = "local-authority-v1"
    private let privateKey: Data
    public let certificate: Data

    public enum Failure: LocalizedError {
        case keychain(OSStatus), command(String), untrusted

        public var errorDescription: String? {
            switch self {
            case .keychain(let status): "Could not access the Network Lab certificate in Keychain (\(status))."
            case .command(let tool): "\(tool) could not complete the certificate operation."
            case .untrusted: "The Network Lab certificate is not trusted for SSL in your login Keychain."
            }
        }
    }

    public static func parseHosts(_ text: String) throws -> [ProxyOrigin] {
        let tokens = text.split { $0.isWhitespace || $0 == "," }
        let origins = try tokens.map { token -> ProxyOrigin in
            let value = token.lowercased()
            let origin = try ProxyOrigin("https://" + value)
            guard value == origin.host || value == origin.authority else {
                throw ProxyError.invalidOrigin
            }
            return origin
        }
        return Set(origins).sorted { $0.description < $1.description }
    }

    /// The public certificate and its private key are stored together so that interrupted setup cannot mismatch them.
    public static func load(createIfNeeded: Bool = false) throws -> Self? {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let query = item.merging([kSecReturnData as String: true]) { _, new in new }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data {
            return try PropertyListDecoder().decode(Self.self, from: bytes)
        }
        guard status == errSecItemNotFound else { throw Failure.keychain(status) }
        guard createIfNeeded else { return nil }

        let authority = try make()
        let attributes = item.merging([
            kSecAttrLabel as String: "Network Lab HTTPS inspection certificate",
            kSecValueData as String: try PropertyListEncoder().encode(authority)
        ]) { _, new in new }
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecDuplicateItem { return try load() }
        guard addStatus == errSecSuccess else { throw Failure.keychain(addStatus) }
        return authority
    }

    static func make() throws -> Self {
        try withTemporaryDirectory { directory in
            try run("/usr/bin/openssl", [
                "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256",
                "-days", "365", "-subj", "/CN=Network Lab Local HTTPS CA",
                "-addext", "basicConstraints=critical,CA:TRUE,pathlen:0",
                "-addext", "keyUsage=critical,keyCertSign,cRLSign",
                "-keyout", "ca.key", "-out", "ca.der", "-outform", "DER"
            ], in: directory)
            return try Self(privateKey: Data(contentsOf: directory.appendingPathComponent("ca.key")),
                            certificate: Data(contentsOf: directory.appendingPathComponent("ca.der")))
        }
    }

    public func installTrust() throws {
        try Self.withTemporaryDirectory { directory in
            try certificate.write(to: directory.appendingPathComponent("Network Lab CA.cer"))
            // The user explicitly initiates this operation. Limit the trust setting to the user and SSL policy.
            let loginKeychain = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Keychains/login.keychain-db")
            try Self.run("/usr/bin/security", ["add-trusted-cert", "-r", "trustRoot", "-p", "ssl",
                "-k", loginKeychain.path, "Network Lab CA.cer"], in: directory)
        }
    }

    public func identity(for origin: ProxyOrigin) throws -> ProxyTLSConfiguration {
        guard origin.scheme == "https" else { throw ProxyError.invalidOrigin }
        return try Self.withTemporaryDirectory { directory in
            try certificate.write(to: directory.appendingPathComponent("ca.der"))
            let isIPv4 = origin.host.split(separator: ".").count == 4 &&
                origin.host.split(separator: ".").allSatisfy { UInt8($0) != nil }
            let subjectAlternativeName = (isIPv4 ? "IP:" : "DNS:") + origin.host
            let extensions = """
            subjectAltName=\(subjectAlternativeName)
            keyUsage=critical,digitalSignature,keyEncipherment
            extendedKeyUsage=serverAuth
            authorityKeyIdentifier=keyid,issuer
            """
            try Data(extensions.utf8).write(to: directory.appendingPathComponent("leaf.cnf"))
            try Self.run("/usr/bin/openssl", [
                "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=Network Lab",
                "-keyout", "leaf.key", "-out", "leaf.csr"
            ], in: directory)
            try Self.run("/usr/bin/openssl", [
                "x509", "-req", "-in", "leaf.csr", "-CA", "ca.der", "-CAform", "DER",
                "-CAkey", "/dev/stdin", "-set_serial", "0x" + UUID().uuidString.replacingOccurrences(of: "-", with: ""),
                "-days", "7", "-sha256", "-extfile", "leaf.cnf", "-out", "leaf.pem"
            ], in: directory, input: privateKey)
            let password = UUID().uuidString
            try Self.run("/usr/bin/openssl", [
                "pkcs12", "-export", "-inkey", "leaf.key", "-in", "leaf.pem", "-out", "leaf.p12",
                "-passout", "stdin"
            ], in: directory, input: Data((password + "\n").utf8))
            return try ProxyTLSConfiguration(identity: Data(contentsOf: directory.appendingPathComponent("leaf.p12")),
                                             password: password)
        }
    }

    private static func withTemporaryDirectory<Result>(_ operation: (URL) throws -> Result) throws -> Result {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-ca.XXXXXX")
        var path = Array(template.path.utf8CString)
        guard mkdtemp(&path) != nil else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let directory = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self),
                            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try operation(directory)
    }

    private static func run(_ executable: String, _ arguments: [String], in directory: URL, input: Data? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = directory
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Avoid inherited OpenSSL configuration and keep private material out of arguments and logs.
        process.environment = ["PATH": "/usr/bin:/bin", "OPENSSL_CONF": "/etc/ssl/openssl.cnf"]
        let pipe = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : pipe
        try process.run()
        if let input {
            defer { try? pipe.fileHandleForWriting.close() }
            try pipe.fileHandleForWriting.write(contentsOf: input)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.command(URL(fileURLWithPath: executable).lastPathComponent)
        }
    }
}
#endif
