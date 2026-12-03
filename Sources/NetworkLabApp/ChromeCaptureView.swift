import AppKit
import NetworkCore
import SwiftUI

struct ChromeCaptureView: View {
    @State private var address = ""
    @State private var includeOtherOrigins = false
    @State private var capture: ChromeCapture?
    @State private var snapshot: ChromeCapture.Snapshot?
    @State private var error: String?
    let suggestedURL: String
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                LabPageTitle("Chrome Capture")
                Spacer()
                Button("Done", action: close)
            }
            Text("Enter the URL to open in a new Chrome session. Network Lab records requests from the same origin in that tab.")
                .foregroundStyle(.secondary)
            HStack {
                TextField("http://localhost:8080/", text: $address)
                    .disabled(active)
                    .onSubmit { if !active { start() } }
                if active {
                    Button("Stop capture") { capture?.stop() }
                } else {
                    Button("Open Chrome", action: start).buttonStyle(.borderedProminent)
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Toggle("Include requests to other origins in this tab", isOn: $includeOtherOrigins)
                .disabled(active)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if let snapshot { Text(snapshot.status).foregroundStyle(.secondary) }
                Spacer()
                Button("Clear") { capture?.clear() }.disabled(snapshot?.exchanges.isEmpty ?? true)
            }
            Table(snapshot?.exchanges ?? []) {
                TableColumn("Method", value: \.method).width(min: 60, ideal: 70)
                TableColumn("Origin") { Text($0.origin.description) }.width(min: 140, ideal: 180)
                TableColumn("Path", value: \.path)
                TableColumn("Status") { Text($0.status.map(String.init) ?? "—") }.width(min: 55, ideal: 65)
                TableColumn("Result", value: \.result).width(min: 70, ideal: 90)
                TableColumn("Time") { Text($0.milliseconds.map { "\($0) ms" } ?? "—") }.width(min: 65, ideal: 85)
                TableColumn("Transfer") { Text($0.transferredBytes.map { "\($0) B" } ?? "—") }.width(min: 70, ideal: 90)
            }
            .overlay {
                if snapshot?.exchanges.isEmpty ?? true {
                    ContentUnavailableView("No requests", systemImage: "network")
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(22)
        .frame(minWidth: 720, minHeight: 450)
        .onAppear { address = suggestedURL }
        .onDisappear { capture?.stop() }
        .task {
            while !Task.isCancelled {
                snapshot = capture?.snapshot
                do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
            }
        }
    }

    private var active: Bool { capture != nil && snapshot?.ended != true }

    private func start() {
        error = nil
        guard let bundleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
              let bundle = Bundle(url: bundleURL), bundle.bundleIdentifier == "com.google.Chrome",
              let executable = bundle.executableURL else {
            error = "Google Chrome is required for browser capture."
            return
        }
        do {
            let session = try ChromeCapture(executable: executable,
                pageURL: address.trimmingCharacters(in: .whitespacesAndNewlines),
                includeOtherOrigins: includeOtherOrigins)
            capture = session
            snapshot = session.snapshot
        } catch { self.error = error.localizedDescription }
    }
}
