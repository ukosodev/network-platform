import AppKit
import CryptoKit
import NetworkCore
import SwiftUI

struct BrowserTrafficView: View {
    @State private var receiver: BrowserCapture?
    @State private var rows: [BrowserRequest] = []
    @State private var selection: UUID?
    @State private var search = ""
    @State private var paused = false
    @State private var failed = false
    @State private var showingSetup = false
    @State private var copied = false
    @AppStorage("network-lab.browser-pairing") private var pairing = ""

    private var filtered: [BrowserRequest] {
        rows.reversed().filter {
            search.isEmpty || $0.url.localizedCaseInsensitiveContains(search)
                || $0.browser.localizedCaseInsensitiveContains(search)
                || $0.method.localizedCaseInsensitiveContains(search) || $0.status.map(String.init) == search
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                LabPageTitle("Live Traffic")
                Spacer()
                LabStatusBadge(title: failed ? "Unavailable" : paused ? "Paused" : "Listening",
                               icon: "circle.fill", color: failed || paused ? .secondary : .green)
                Button(paused ? "Resume" : "Pause") {
                    paused.toggle()
                    receiver?.setCapturing(!paused)
                }
                .disabled(receiver == nil)
                Button("Clear") {
                    receiver?.clear()
                    rows = []
                    selection = nil
                }
                .disabled(rows.isEmpty)
                Button("Connect browser…") { showingSetup = true }
            }
            TextField("Filter by URL, browser, method or status", text: $search)
                .textFieldStyle(.roundedBorder)
            if failed {
                ContentUnavailableView("Browser capture unavailable", systemImage: "network.slash",
                    description: Text("Close other copies of Network Lab and reopen this window."))
            } else if rows.isEmpty {
                ContentUnavailableView(paused ? "Capture paused" : "Waiting for browser traffic",
                    systemImage: paused ? "pause.circle" : "safari",
                    description: Text("Connect Safari or Chrome once, then browse normally."))
            } else {
                Table(filtered, selection: $selection) {
                    TableColumn("Browser", value: \.browser).width(62)
                    TableColumn("Method", value: \.method).width(65)
                    TableColumn("Status") { row in
                        Text(row.status.map(String.init) ?? (row.failed ? "Failed" : "—"))
                            .foregroundStyle(row.failed ? Color.red : Color.primary)
                    }.width(65)
                    TableColumn("URL", value: \.url)
                }
                if let row = rows.first(where: { $0.id == selection }) {
                    Text(verbatim: row.url)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            do {
                failed = false
                if Data(base64Encoded: pairing)?.count != 32 {
                    pairing = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
                }
                guard let key = Data(base64Encoded: pairing) else { return }
                let receiver = try BrowserCapture(pairingKey: key)
                self.receiver = receiver
                receiver.setCapturing(!paused)
                defer { self.receiver = nil }
                while !Task.isCancelled {
                    rows = receiver.requests
                    try await Task.sleep(for: .milliseconds(300))
                }
            } catch is CancellationError {
            } catch {
                failed = true
            }
        }
        .sheet(isPresented: $showingSetup, onDismiss: { copied = false }) {
            VStack(alignment: .leading, spacing: 12) {
                LabPageTitle("Connect Safari or Chrome")
                Text("Enable the Network Lab extension and allow access to the sites you want to inspect. Open the extension and paste this pairing code once.")
                HStack {
                    Button(copied ? "Copied" : "Copy pairing code") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pairing, forType: .string)
                        copied = true
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pairing.isEmpty)
                    Button("Extension files") {
                        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                            .deletingLastPathComponent().deletingLastPathComponent()
                        NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent("BrowserExtension")])
                    }
                    Spacer()
                    Button("Done") { showingSetup = false }
                }
                Text("Requests appear here while Network Lab is open. Traffic stays on this Mac.")
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(width: 475)
        }
    }
}
