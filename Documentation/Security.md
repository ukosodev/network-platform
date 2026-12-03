# Development proxy security model

The macOS proxy binds to IPv4 loopback on a system-assigned port. It requires a random per-session Basic proxy credential before forwarding HTTP requests or establishing a TLS connection. Configuration limits routing to exact scheme, hostname and port combinations. The upstream transport uses system libcurl, disables ambient proxy settings and redirect following, and independently validates HTTPS peer certificates and hostnames.

Explicit client sessions accept a separate TLS leaf identity for each inspected HTTPS origin. PKCS#12 import requests in-process memory storage on macOS 15 or later. The transport uses the leaf key for TLS server authentication. For automatic macOS sessions, an explicitly enabled exact public HTTPS host receives a short-lived leaf from a per-user authority. The signing key is stored in the user's Keychain and passed to the certificate tool without including it in arguments or writing it into the proxy configuration. Trust installation is triggered by the user and scoped to the user's SSL policy. It checks the CONNECT authority and the inner HTTP Host against the configured origin. Selective interception uses Apple's deprecated Secure Transport server API with a minimum of TLS 1.2. The current version targets explicit development clients. Verify corporate policy, managed-device and VPN compatibility separately before using it with corporate traffic.

Explicit client sessions retain at most 200 exchanges in memory. Automatic macOS sessions retain up to 1,000. It shows header names and excludes the proxy credential, header values by default, and query string contents. Opt-in previews can expose plaintext secrets contained in bodies. Drafts created with previews retain only a small allowlist of header values and a bounded complete UTF-8 body. Clear and stop remove inspector records. The request editor can contain user-entered values while the session is active.

The script editor accepts only JSON values matched to four bounded declarative actions. It has no general-purpose runtime, interpolation, external callbacks, filesystem access or permission to create new upstream destinations. Arbitrary code execution is outside the current design and would require OS-enforced isolation.

Automatic macOS capture configures the active IPv4 and IPv6 network services. The PAC routes HTTP and HTTPS on standard and custom ports. It also routes private IP literals, localhost and local hostnames to the proxy when the browser honors the PAC. It preserves a direct fallback when the local proxy is unreachable. The dedicated loopback listener accepts local clients without the session credential because the system cannot supply that credential uniformly. For automatic routing, the proxy verifies the resolved destination address against its public or local address policy. Public hostnames cannot use private endpoints through the proxy. The automatic local route accepts loopback and private addresses and rejects link-local addresses. HTTPS connections retain end-to-end TLS unless the user enables inspection for the exact hostname. Query strings, header values and text body previews for inspected hosts are opt-in per session and omitted from HAR exports. The inspector redacts common credential headers. The simulator trust action requires an explicit confirmation, targets the selected booted simulator and supplies only the authority’s public certificate.

The app declines to replace an enabled proxy. It journals its PAC changes before committing them and restores only PAC settings it still owns. A recovery action is available after interrupted sessions. macOS authorizes network configuration using System Configuration. Capture leaves VPN policy untouched. Compatibility on managed Macs requires separate validation.

Mac capture can optionally use a loopback SOCKS5 upstream for public traffic. The proxy checks the locally resolved address before asking SOCKS5 to connect to that numeric address. It uses the original hostname for the TLS handshake and verification. SOCKS5 failures return a gateway error, and the active PAC offers no direct fallback for requests selected for proxying. Explicitly configured local destinations retain their local route.

Browser capture launches an isolated Chrome instance with a fresh private directory and attaches only to the initial inspection tab through inherited anonymous pipes. It listens on no debugging socket. The view retains bounded request metadata and drops query strings, headers and bodies from capture records. Chrome validates TLS normally and uses its own network settings. Stopping capture closes that Chrome instance and removes its temporary profile on exit.

The phase-zero synthetic CLI continues to use the controls below.

## Phase 0 security model

The first milestone is a local HTTP relay for a synthetic fixture. The relay and its upstream stay on loopback. A client presents an explicit capability token and uses the single upstream selected at startup. Client input cannot select a forwarding destination. The response transformation substitutes a fixed synthetic body and sets a fixed header. The application displays in-memory request and response metadata.

### Assets and trust boundaries

- The capability token grants access to the fixture relay. Treat it as session data and exclude it from traffic records, logs and forwarded headers.
- Both the local client and fixture upstream supply untrusted HTTP input. The fixture upstream is part of the controlled test setup. Its headers and payloads remain untrusted even when the destination is expected.
- The native UI consumes bounded metadata and displays the two built-in fixture bodies. The traffic records exclude authorization headers, cookies, query strings and arbitrary bodies.
- The relay leaves system proxy settings, managed trust settings and certificate stores untouched. Keep the fixture address fixed, reject other destinations and prevent redirect following by the relay.

### Initial risk register

| Risk | Control or release gate | Verification |
| --- | --- | --- |
| An unrelated client reaches the local listener | Bind to loopback and require the capability on every forwarded request | Check missing, invalid and valid capabilities. Verify the peer addresses used by the listener. |
| A request causes unintended network egress | Use a preconfigured loopback fixture. Reject unsupported destinations and methods before forwarding. Disable upstream redirect following and ambient proxy use. | Check that rejected requests never reach the fixture and that upstream redirects trigger no further request. |
| Sensitive request or response data enters the inspector | Record only required metadata. Keep records in memory with a finite retention limit. Omit credentials, header values, bodies and query strings. | Send synthetic markers and inspect the recorded fields. Check retention under repeated requests. |
| A slow client or untrusted response exhausts resources | Bound read time, buffered bytes, concurrent connections and retained metadata. Close malformed and unsupported requests. | Exercise timeouts, oversized messages, concurrency limits and clean shutdown. |
| A local process impersonates the HTTP fixture | Run the fixture as part of the controlled local setup. Treat it as synthetic plaintext and keep secrets out of the workflow. | Validate fixture startup and lifecycle management. Host-level process isolation remains outside this HTTP test. |
| Certificate or trust changes affect unrelated tools | TLS interception and trust changes remain outside this milestone. Require scoped trust, upstream hostname validation and demonstrated private-key protection before enabling interception. | Run certificate lifecycle, invalid-certificate and managed-device checks on a representative Mac. |
| A future script executes with excessive privileges | The milestone uses a fixed transformation. Require OS-enforced worker isolation, authenticated IPC, resource limits and termination before enabling scripts. | Validate the worker and its entitlement profile on macOS. |

### Phase 0 validation record

Dependency additions require a recorded purpose, version pin, licence and security review of direct and transitive dependencies. Keep publication and distribution private pending authorization.

Record test evidence separately from the design controls above. The Phase 0 HTTPS exit criteria remain open until a synthetic interception test demonstrates authorization, upstream certificate validation and private-key protection. Native Apple Silicon execution, App Sandbox and XPC behavior, managed-device trust, VPN compatibility and developer tooling non-regression require representative macOS validation.
