#if os(macOS)
import CryptoKit
import Foundation
import ProxyTransport
import Security

public struct CertificateDiagnostics: Sendable {
    public enum HostMatch: Equatable, Sendable {
        case matches
        case mismatch
        case inconclusive
    }

    public enum SystemTrust: Equatable, Sendable {
        case trusted
        case rejected(reason: String)
    }

    public enum DiagnosticError: LocalizedError {
        case unavailable
        case invalidOrigin
        case invalidIdentity
        case evaluationUnavailable

        public var errorDescription: String? {
            switch self {
            case .unavailable: "Certificate diagnostics require macOS 15 or later."
            case .invalidOrigin: "Select an HTTPS origin to check its TLS identity."
            case .invalidIdentity: "Check that the file is a supported PKCS#12 leaf identity and that its password is correct."
            case .evaluationUnavailable: "The macOS certificate evaluation could not run locally."
            }
        }
    }

    public let sha256Fingerprint: String
    public let hostMatch: HostMatch
    public let systemTrust: SystemTrust

    public static func inspect(_ identity: ProxyTLSConfiguration, for origin: ProxyOrigin) throws -> Self {
        guard #available(macOS 15, *) else { throw DiagnosticError.unavailable }
        guard origin.scheme == "https" else { throw DiagnosticError.invalidOrigin }
        guard !identity.identity.isEmpty, identity.identity.count <= 131_072,
              !identity.password.utf8.contains(0),
              let imported = identity.identity.withUnsafeBytes({
                  proxy_import_identity($0.baseAddress, $0.count, identity.password)
              }) else { throw DiagnosticError.invalidIdentity }
        defer { proxy_free_identity(imported) }
        guard let der = proxy_identity_copy_certificate(imported),
              let certificate = SecCertificateCreateWithData(nil, der) else { throw DiagnosticError.invalidIdentity }

        let fingerprint = SHA256.hash(data: der as Data).map { String(format: "%02X", $0) }.joined()
        let systemResult = try evaluate(certificate, host: origin.host)
        let hostMatch: HostMatch
        switch systemResult {
        case nil: hostMatch = .matches
        case errSecHostNameMismatch: hostMatch = .mismatch
        default:
            // Use an anchor limited to this in-memory diagnostic to isolate hostname checks from
            // an untrusted issuer. The separate system trust result always uses the normal anchors.
            switch try evaluate(certificate, host: origin.host, anchorLeaf: true) {
            case nil: hostMatch = .matches
            case errSecHostNameMismatch: hostMatch = .mismatch
            default: hostMatch = .inconclusive
            }
        }

        return Self(sha256Fingerprint: fingerprint, hostMatch: hostMatch,
                    systemTrust: systemResult.map { .rejected(reason: trustFailure($0)) } ?? .trusted)
    }

    private static func evaluate(_ certificate: SecCertificate, host: String, anchorLeaf: Bool = false) throws -> OSStatus? {
        let ssl = SecPolicyCreateSSL(true, host as CFString)
        let offlineRevocation = CFOptionFlags(kSecRevocationUseAnyAvailableMethod | kSecRevocationNetworkAccessDisabled)
        guard let revocation = SecPolicyCreateRevocation(offlineRevocation) else {
            throw DiagnosticError.evaluationUnavailable
        }
        var result: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, [ssl, revocation] as CFArray, &result) == errSecSuccess,
              let trust = result,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else {
            throw DiagnosticError.evaluationUnavailable
        }
        if anchorLeaf {
            guard SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else {
                throw DiagnosticError.evaluationUnavailable
            }
        }
        var error: CFError?
        guard !SecTrustEvaluateWithError(trust, &error) else { return nil }
        guard let error, let code = OSStatus(exactly: CFErrorGetCode(error)) else {
            throw DiagnosticError.evaluationUnavailable
        }
        return code
    }

    private static func trustFailure(_ code: OSStatus) -> String {
        switch code {
        case errSecHostNameMismatch: "The certificate does not match the selected host."
        case errSecCertificateExpired: "The certificate has expired. Select a current leaf identity."
        case errSecCertificateNotValidYet: "The certificate is not valid yet. Check its dates and the system clock."
        case errSecNotTrusted, errSecCreateChainFailed:
            "macOS could not build a trusted local chain. Check the approved test CA and available intermediates."
        default: "macOS rejected the local certificate evaluation (\(code)). Check the certificate and its trust chain."
        }
    }
}
#endif
