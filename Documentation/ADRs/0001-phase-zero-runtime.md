# ADR 0001 — Phase 0 runtime

## Context

The product targets native macOS on Apple Silicon. The initial development host runs Linux x86-64. The first executable milestone needs to verify routing, authorization and bounded traffic handling independently of the UI and TLS stack.

## Decision

Use Swift 6 with Swift Package Manager. Keep the synthetic lab in a portable core shared by the CLI and the macOS SwiftUI target. A small POSIX wrapper owns loopback socket operations and deadlines. Accept a single fixed synthetic request and forward a freshly constructed request to the private fixture listener. Keep traffic metadata in memory.

## Alternatives and trade-offs

SwiftNIO remains the candidate for general HTTP protocol support and is subject to dependency review. The POSIX wrapper makes the synthetic milestone testable without adding third-party packages, at the cost of supporting only a fixed exchange. Expanding the lab into a general HTTP parser would exceed this decision. The Apple Network framework would constrain the core tests to Apple platforms.

## Security and evidence

The runtime has no DNS or remote destinations, sends no caller-supplied bytes upstream and leaves trust and proxy configuration untouched. Swift 6.0.3 on Linux built the CLI and passed the six integration tests. The macOS CI job is configured and awaits a run. Apple Silicon launch, certificate signing and protection, TLS validation, and OS sandbox behavior remain open.
