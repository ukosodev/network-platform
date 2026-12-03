#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import NetworkCore

@available(macOS 15, *)
@Test func certificateDiagnosticsSeparatesHostMatchFromLocalTrust() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }

    let config = """
    [req]
    distinguished_name = subject
    [subject]
    [root]
    basicConstraints = critical,CA:TRUE
    keyUsage = critical,keyCertSign,cRLSign
    [leaf]
    subjectAltName = DNS:diagnostics.test
    keyUsage = critical,digitalSignature,keyEncipherment
    extendedKeyUsage = serverAuth
    """
    try Data(config.utf8).write(to: directory.appendingPathComponent("leaf.cnf"))
    try runOpenSSL(in: directory, arguments: [
        "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=Diagnostics Test CA", "-config", "leaf.cnf", "-extensions", "root",
        "-keyout", "root.key", "-out", "root.pem"
    ])
    try runOpenSSL(in: directory, arguments: [
        "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=diagnostics.test",
        "-config", "leaf.cnf", "-keyout", "leaf.key", "-out", "leaf.csr"
    ])
    try runOpenSSL(in: directory, arguments: [
        "x509", "-req", "-in", "leaf.csr", "-days", "1", "-CA", "root.pem",
        "-CAkey", "root.key", "-CAcreateserial", "-out", "leaf.pem",
        "-extfile", "leaf.cnf", "-extensions", "leaf"
    ])
    try runOpenSSL(in: directory, arguments: ["x509", "-in", "leaf.pem", "-outform", "DER", "-out", "leaf.der"])
    try runOpenSSL(in: directory, arguments: [
        "pkcs12", "-export", "-inkey", "leaf.key", "-in", "leaf.pem", "-out", "leaf.p12", "-passout", "pass:fixture"
    ])

    let p12 = try Data(contentsOf: directory.appendingPathComponent("leaf.p12"))
    let der = try Data(contentsOf: directory.appendingPathComponent("leaf.der"))
    let expected = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined()
    let identity = ProxyTLSConfiguration(identity: p12, password: "fixture")

    let matching = try CertificateDiagnostics.inspect(identity, for: ProxyOrigin("https://diagnostics.test"))
    #expect(matching.sha256Fingerprint == expected)
    #expect(matching.hostMatch == .matches, "System trust result: \(matching.systemTrust)")
    #expect(matching.systemTrust != .trusted)

    let other = try CertificateDiagnostics.inspect(identity, for: ProxyOrigin("https://outside.test"))
    #expect(other.hostMatch == .mismatch, "System trust result: \(other.systemTrust)")
    #expect(other.systemTrust != .trusted)
    #expect(throws: CertificateDiagnostics.DiagnosticError.invalidIdentity) {
        try CertificateDiagnostics.inspect(ProxyTLSConfiguration(identity: p12, password: "wrong"),
                                           for: ProxyOrigin("https://diagnostics.test"))
    }
}

private func runOpenSSL(in directory: URL, arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    process.currentDirectoryURL = directory
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
}
#endif
