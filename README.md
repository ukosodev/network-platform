# Network Lab

Network Lab is a native macOS proxy for debugging explicitly configured HTTP and HTTPS origins. The original synthetic exchange is also available as the `network-lab` command.

## Run locally

Open `Package.swift` in Xcode 16 or later. Select **NetworkLabApp** and **My Mac**, then choose **Product → Run**. Alternatively, with Xcode selected as your developer tools, run:

```sh
swift run NetworkLabApp
swift test
```

The app runs on macOS 14 or later. HTTPS interception requires macOS 15 or later.

### Browser traffic

Open Network Lab, then browse in Safari or Chrome. **Live Traffic** starts recording automatically using the active macOS network service. Approve the macOS proxy prompt if it appears. Public HTTP and HTTPS are captured on standard and custom ports, with IPv4 and IPv6 destinations. Local web services are captured when the client sends them through the macOS proxy. Browsers can bypass the system proxy for some destinations, including loopback. HTTP rows show the path and method. Encrypted HTTPS connections show the host until you enable HTTPS inspection.

To see individual HTTPS requests, select an encrypted connection and click **Inspect HTTPS for this host…**. The first time, approve the Network Lab certificate for SSL in your login Keychain. Then reload the site. Network Lab remembers the exact hosts you enable and issues their certificates automatically. Open **Session → HTTPS Inspection…** to add or disable hosts. Paste a list of exact hosts to enable inspection together. The same panel can show full URLs, header values, and bounded text body previews for the current session. Common credential headers such as Authorization and Cookie are redacted.

The browser extension remains available under **Browser extension…**.

### Proxy tools

Open **Proxy tools → Configure proxy…** to set up a scoped proxy session with editing and replay. Use **⌘K** for the command palette.

2. Search or filter captured requests by method and status. Select an exchange to view headers and opt-in body previews. A text response changed by a rule can be viewed before and after the change. Use **Edit and replay** to edit the sanitized draft or **Copy request as cURL** to copy just its method and URL.
3. In **Rules**, create an exact-path rule to rewrite the request path, replace a POST, PUT, or PATCH body, set a request or response header, edit the response status, replace an HTTP 200 response body, block the request, or return a mock. A same-origin path rewrite preserves the query. For a mock, **Map Local…** copies a UTF-8 text or JSON file into the response draft. **Map Remote** remaps an empty GET or HEAD to a configured origin and uses the destination URL's query. It drops the original query and request headers. Use the up and down controls to adjust visual rule order.
4. In **Scripts**, use **Test script…** to evaluate the editor and visual rules against a synthetic response without sending a request. Apply the prefilled example and send a GET to `/script` on the same origin. Scripts are JSON arrays of declarative rules. The rules have no access to the shell, filesystem, network APIs or traffic variables. Visual rules run before script rules. A matching block takes precedence over mocks and returns HTTP 403. When multiple mocks match, the first one supplies the response. Apply reports overlapping writes to the same part of an exchange. Open and save JSON scripts from **Scripts**, or export the visual rules as JSON to store in Git.

From a selected exchange, **Create Mock…** scopes a new rule to that origin, path and method. Choose a status, text or JSON body and optional delay up to two seconds. Compare the dry-run result with the capture, then activate the mock. **Create Script…** opens the same draft as a declarative script after testing. The script remains a draft until you apply it. Query values and headers are excluded from both drafts. A captured body is prefilled only when the opted-in UTF-8 preview contains the complete response.

Use **Break on Request** on a selected exchange to pause matching live traffic for the exact origin, path and HTTP method. The paused request can be cancelled or forwarded with an edited path. The original query stays attached. Body editing is available only for complete UTF-8 previews when body capture is enabled. Two requests can wait for up to 20 seconds each. Disarming releases the waiting connections with cancellation, and an expired request returns HTTP 504. The composer bypasses live breakpoints.

Use **Break on Response** to pause a matching response before sending it to the client and recording the exchange. Edit the status or a complete UTF-8 body when previews are enabled. Select multiple inspector rows to **Replay selected…** in capture order when every selected row has a replay-safe draft.

Use **Actions → Columns** to customise the traffic table. Select two exchanges and choose **Compare selected…** to compare headers by name, status, timing, sizes and complete JSON previews. Use one JSON pointer per line to ignore fields. The comparison falls back to original text for numbers beyond its safe precision. Body values appear when you choose **Show payloads**. To compare a rewritten response with the original, use **Compare rewrite…** in that exchange's action menu. Request and response panes offer searchable text and an expandable JSON tree when a valid preview is available.

The **Scripts** editor highlights JSON, suggests declarative rule fields with **Control–Space**, validates edits and formats the source. It uses the same apply and dry-run controls as the rules workspace.

A local optimized Smart Diff benchmark compared two 5,361-byte JSON previews with 140 changes over 120 repetitions. Median comparison time was 1.20 ms and p95 was 1.41 ms. This measures the diff engine. Startup, rendering under load and 100,000-exchange sessions are separate performance checks.

## Capture Safari, Chrome and other macOS apps

Automatic capture supports clients that honor the macOS proxy. A web request to a private IP, localhost, or a local hostname can be captured when the client honors the PAC. Public hostnames that resolve to private addresses and link-local services go direct when detected by the PAC. Network Lab checks the resolved address before forwarding. It binds to loopback and leaves an existing proxy configuration in place.

Choose **Stop capture** to restore the prior proxy settings. After an interrupted capture, Network Lab attempts recovery at the next launch. **Capture Mac traffic on launch** can be disabled in Preferences. Use **Configure Mac capture with custom certificates…** after stopping if you need to inspect a development service with your own PKCS#12 identity.

The automatic HTTPS certificate is trusted only after you approve it. To remove it, stop inspection and delete **Network Lab Local HTTPS CA** in the login Keychain. Network Lab verifies upstream TLS independently.

## Use Cloudflare WARP with Mac capture

- **WARP tunnel mode:** Connect WARP before starting Mac capture. Network Lab uses the Mac’s routing and Cloudflare’s split-tunnel rules determine where outbound connections go.
- **WARP Local Proxy mode:** Enable Local Proxy in Cloudflare WARP. In Network Lab, stop capture, open **Settings**, enable **Use Cloudflare WARP Local Proxy**, enter the SOCKS5 port (defaults to `40000`), then start Mac capture. The **Session** menu shows the selected route. Public requests handled by Network Lab fail if the SOCKS5 service is unavailable. The Mac still resolves names, and captured local development traffic uses its ordinary route.

An ordinary HTTPS connection remains encrypted. To inspect HTTPS, trust the Network Lab certificate on the client and enable inspection for the host. Network Lab independently verifies the upstream certificate and hostname. Managed Gateway settings can affect the route and certificate trust.

## Capture Chrome without proxy setup

In the isolated Chrome capture tool, enter the page URL and click **Open Chrome**. Network Lab starts a separate Chrome session and watches the tab it opens. The proxy can be stopped.

The view shows HTTP and HTTPS request metadata such as method, origin, path, status and timing. It captures the selected origin by default. Enable **Include requests to other origins in this tab** to include cross-origin requests that Chrome reports for that tab. The capture leaves the normal Chrome profile and macOS networking untouched. HTTPS uses Chrome's normal certificate validation. Certificate errors are reported as failed requests.

This is a read-only capture. Follow the proxy setup below for traffic modification and mocks.

## Connect a development service

Choose **Configure…** and enter one exact origin per line, such as `http://127.0.0.1:8080`. The app shows a loopback port and uses a per-session Basic proxy credential. Configure the proxy on an individual client or use the copied curl command. It contains the session credential.

For HTTPS, configure the exact `https://host:port` origin and supply a password-protected PKCS#12 leaf identity with a SAN for that host. Supply a leaf signed directly by your test CA, with no Basic Constraints extension. The selected client must trust the matching test CA for that request, for example via curl's `--cacert`. The proxy validates the upstream certificate and hostname independently. If the upstream uses a private CA, supply its PEM file in the corresponding upstream CA field.

The proxy intercepts only configured HTTPS origins. Other CONNECT destinations are rejected. The app leaves the system proxy and trust settings untouched.

This version accepts HTTP/1.1 with fixed-length request bodies. It closes the client connection after one exchange and supports up to 1 MiB per body. The inspector retains up to 200 exchanges in memory. It captures header names and omits query strings. UTF-8 body previews are opt-in. Replay drafts omit sensitive header values and are unavailable for requests with omitted query strings or bodies.

Use **Pause recording** to suspend history while the proxy continues forwarding. **Export HAR…** writes visible rows as metadata-only HAR 1.2. It includes origins and paths and omits query strings, headers, cookies and payloads.

See [Security](Documentation/Security.md) for the controls and remaining platform checks.

## Standalone API client

Open **API Client** with or without a capture session. Compose REST requests with a method, URL, headers and body. For GraphQL, enter the operation, optional operation name and a JSON variables object. The client supports Basic and Bearer authentication in memory. An API key can be entered in a header according to the API's contract. The client connects directly, verifies upstream TLS and does not follow redirects.

**Open in API Client** turns an inspector row into an editable request. The draft uses the existing replay-safe data when available. Captures without a replay-safe draft carry only the method and URL path. Query values and captured credentials are omitted.

Click **New…** next to **Environment** to create a named environment with an HTTP or HTTPS origin and optional `name=value` variables. Enter `{{baseURL}}/path` as the request URL. Use `{{name}}` in URLs, header values, REST text bodies and GraphQL variables JSON. Values are substituted literally before validation, so supply URL encoding or JSON escaping where needed. A selected environment limits the request to its exact origin. Select **None** to send requests with literal fields. Environment definitions last until the app quits. Switching environments clears the Basic and Bearer fields. Headers you enter manually stay in the draft.

Choose **Save collection…** in the API Client to export the current request as versioned JSON. The export includes the origin, path, method, selected content headers and a status assertion. It omits query values and authentication. The save panel allows you to include the body after reviewing it. The JSON file accepts multiple requests in order, optional folder labels, collection variables, and a `bodyContains` assertion in `expect` alongside `status`.

Run the collection with `swift run network-lab api-run collection.json`. Use `--origin` to run the same paths on a different origin and `--junit results.xml` for CI reporting. The command exits with status 1 if a request or assertion fails. Collection authentication, OpenAPI import, and pre-request and post-response scripts remain outside this workflow.

## Mobile Toolkit

Open **Mobile Toolkit → Devices** and click **Detect devices**. Discovery uses Xcode’s Simulator and device tools and Android SDK Platform-Tools. Install the Android SDK in its default macOS location or set `ANDROID_HOME` in the environment that launches Network Lab. The list includes connected physical devices. Network Lab’s listener is local to the Mac, so physical devices appear for reference.

For iOS Simulator, open Network Lab first and then run your app or open Safari in the simulator. **Live Traffic** records requests from clients that honor the macOS proxy. Standard HTTPS connections show the destination before any certificate setup. To inspect individual HTTPS requests, enable HTTPS inspection for the host and trust the corresponding CA on that simulator.

For an Android emulator or a simulator client that overrides the system proxy, start an explicit session with **Configure…** and select the development origins to capture. Set your debug HTTP client to use the host and port shown in the toolkit and the same per-session Basic proxy credential shown by **Copy curl command** in the main window. The Android Emulator reaches Mac loopback through [10.0.2.2](https://developer.android.com/studio/run/emulator-networking-address). Use a client that supports authenticated forward proxies for HTTP and HTTPS CONNECT.

For iOS HTTPS, select the booted simulator under **Mobile Toolkit → Devices** and choose **Trust Network Lab Certificate…**. This installs the public certificate in the selected simulator. For a custom CA, choose **Copy test CA setup command…** and select the public certificate of the CA that signed the proxy’s leaf identity. Review the [simulator-specific command](https://developer.apple.com/documentation/Xcode-Release-Notes/xcode-11_4-release-notes) before running it. On Android, reference the public test CA in the debuggable build’s [Network Security Configuration](https://developer.android.com/privacy-and-security/security-config). Leave the network and trust configuration of release builds under the app’s normal controls. Use the link field in **Devices** to dispatch an HTTPS Universal Link or Android App Link, or a custom scheme, to the selected booted target. Check the resulting screen in the app under test.

In **Scenarios**, name the run, select iOS or Android, optionally enter an app version and click **Record scenario**. Exercise the app through the proxy, then select **Finish recording**. Inspector pause and clear apply to the capture of in-flight exchanges. The scenario keeps completed proxy-client requests and preserves up to 500 records. To compare runs, select a baseline and a recording. The table aligns rows by origin, method and path, and shows request count, body bytes, maximum elapsed time and HTTP errors. **Repeat candidates** are repeated successful GET or HEAD requests without query strings. **Extra calls** are counts above the baseline for that endpoint. Inspect these signals to decide which calls are unnecessary.

Choose **Export for bug report…** to save a JSON recording. The file includes scenario labels and origins, paths, timestamps, HTTP status, timing and sizes. It excludes query strings, headers, credentials and bodies. Review paths for sensitive identifiers before sharing. Import a saved file to compare recordings.

**Proxy connectivity** can add 500 ms of response delay or return HTTP 503 without reaching the upstream. These settings apply to the current proxy session. In the inspector, use **Create Mock… → Presets** to simulate feature flags or a country response. A country-scoped mock matches one `X-Test-Country` header with the selected two-letter code. The debug client supplies that header. Test the mock and choose **Export mobile fixture…** to save the edited response as a portable JSON fixture. Add it as an XCTest resource or an Android test asset, then load its status, content type and body into your test stub. Review any captured response data before committing a fixture.

### Record a UI test or check a traffic budget

Run the test launcher as a child of Network Lab and supply its absolute executable path after `--`:

```sh
swift run network-lab mobile-record ios checkout 1.4 http://127.0.0.1:8080 checkout.json -- /absolute/path/to/run-ui-tests
swift run network-lab mobile-check checkout.json 30 500000 1200
```

The child receives `NETWORK_LAB_PROXY_HOST`, `NETWORK_LAB_PROXY_PORT`, `NETWORK_LAB_PROXY_USER` and `NETWORK_LAB_PROXY_PASSWORD`. Pass those values to your debug client through the test harness, for example via the XCTest app’s launch environment. Keep the session credential out of test output. For HTTPS, the parent accepts `NETWORK_LAB_TLS_IDENTITY` as a PKCS#12 path, `NETWORK_LAB_TLS_PASSWORD` as its password and optionally `NETWORK_LAB_UPSTREAM_CA` as an upstream CA path. The recording is written when the child exits, including when tests fail, and the launcher preserves the test exit status. The budget check fails for incomplete or empty recordings and for violations of request count, total response body bytes or maximum request duration.

### Mobile scenario plans

Load [checkout.plan.json](Examples/Mobile/checkout.plan.json) from **Mobile Toolkit → Scenarios → Load scenario plan…**. Set the exact origin and your debug app’s deep link in the plan. Start a proxy session with that origin, choose the platform and app version, then start the recording. The plan prefills the link in **Devices** for you to dispatch to the selected simulator or emulator. Its mocks and network profile apply to client requests at the selected origin while recording.

Use `normal`, `highLatency` (repeatable variable delay), `constrained` (response-size-based delay at a modeled 128 KiB/s, with a two-second ceiling on transfer delay), `intermittent` (HTTP 503 every fourth request), or `offline` (HTTP 503 for all matching requests). The constrained profile delays buffered responses to model slower transfers. The rate applies to the simulated delay. A mock may have a two-letter `country` matched against `X-Test-Country`. Use a mock JSON body with the feature flags expected by your debug client.

Route templates normalize full path segments such as `/orders/{id}` for comparison. The first matching template wins. Repeat detection checks the original concrete path and counts eligible repeats within one second. Comparisons highlight endpoints missing from the baseline and show changes in counts, payload size and maximum latency. The budget limits the full candidate recording. Store the plan with your tests and choose synthetic data for mocks.

```sh
swift run network-lab mobile-run Examples/Mobile/checkout.plan.json ios 1.4 ios.json -- /absolute/path/to/ios-test-runner
swift run network-lab mobile-run Examples/Mobile/checkout.plan.json android 1.4 android.json -- /absolute/path/to/android-test-runner
swift run network-lab mobile-compare Examples/Mobile/checkout.plan.json ios.json android.json
```

The launchers receive the four proxy variables described above and `NETWORK_LAB_SCENARIO_LINK` when the plan has a link. In XCTest, bridge the proxy configuration to the debug app through [launchEnvironment](https://developer.apple.com/documentation/xcuiautomation/xcuiapplication/launchenvironment) and open the plan link from your test. In Android instrumentation, feed the configuration into your debug client through your test harness and dispatch the same link. Keep session credentials out of launch output and test artifacts. A failed test keeps its exit status and the capture. A successful test with a budget violation exits with status 1.

From a host runner inside the session, `network-lab mobile-probe <https-url> <public-test-ca.pem>` checks the local proxy listener, CONNECT authentication and the presented TLS leaf. It performs a GET and contributes one request to the recording when it succeeds. Run the device test as well to verify the app’s actual routing and trust.

## Standalone mock server

Save a UTF-8 JSON definition and run `swift run network-lab mock-serve mocks.json`. The command prints the loopback HTTP address. Use that address in your local test client and stop the process to reset the sequences.

```json
{
  "schemaVersion": 1,
  "routes": [
    {
      "method": "GET",
      "target": "/checkout?page=2",
      "country": "ES",
      "responses": [
        {"status": 429, "headers": {"retry-after": "1"}, "body": "Try again"},
        {"status": 200, "body": "Recovered", "delayMilliseconds": 120}
      ]
    }
  ]
}
```

A route matches method and exact target, including query. Use `X-Test-Country` for a country-specific route. Requests advance that route's response sequence, and the final response repeats. Optional `closeConnection` closes the socket without sending a response. Optional `partialBodyBytes` sends a prefix then closes with the original content length. Use `delayMilliseconds` to hold the response for up to two seconds while exercising a client's timeout.
