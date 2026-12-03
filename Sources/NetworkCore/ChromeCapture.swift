#if os(macOS)
import BrowserPipe
import Darwin
import Dispatch
import Foundation

public final class ChromeCapture: @unchecked Sendable {
    public struct Snapshot: Sendable {
        public let exchanges: [ChromeExchange]
        public let status: String
        public let ended: Bool
    }

    private struct CaptureError: LocalizedError {
        let errorDescription: String?
    }

    private let queue = DispatchQueue(label: "network-lab.chrome-capture")
    private let snapshotState: Locked<Snapshot>
    private let profile: URL
    private let pageURL: String
    private let child: pid_t
    private let reader: DispatchSourceRead
    private let processMonitor: DispatchSourceProcess
    private let incoming: Int32
    private let outgoing: Int32

    // The following state is confined to queue.
    private var traffic: ChromeTraffic
    private var frame = Data()
    private var droppingFrame = false
    private var sessionID: String?
    private var stopping = false
    private var ended = false

    public init(executable: URL, pageURL: String, includeOtherOrigins: Bool = false) throws {
        let request = ProxyRequest(method: "GET", url: pageURL)
        let destination = try request.validated()
        self.pageURL = destination.origin.description + destination.target
        traffic = ChromeTraffic(origin: includeOtherOrigins ? nil : destination.origin)
        snapshotState = Locked(Snapshot(exchanges: [], status: "Starting Chrome…", ended: false))

        let profile = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-chrome-\(UUID())")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var child: pid_t = 0
        var incoming: Int32 = -1
        var outgoing: Int32 = -1
        let error = browser_spawn(executable.path, "--user-data-dir=\(profile.path)", &child, &incoming, &outgoing)
        guard error == 0 else {
            try? FileManager.default.removeItem(at: profile)
            throw CaptureError(errorDescription: "Could not launch an isolated Chrome session (error \(error)).")
        }

        self.profile = profile
        self.child = child
        self.incoming = incoming
        self.outgoing = outgoing
        reader = DispatchSource.makeReadSource(fileDescriptor: incoming, queue: queue)
        processMonitor = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        reader.setEventHandler { [weak self] in self?.readMessages() }
        processMonitor.setEventHandler { self.finish() }
        reader.resume()
        processMonitor.resume()
        queue.async {
            self.send(id: 1, method: "Target.getTargets")
        }
        queue.asyncAfter(deadline: .now() + .seconds(12)) { [weak self] in
            guard let self, self.snapshot.status == "Starting Chrome…" else { return }
            self.close("Chrome did not initialize capture. Check whether browser policy allows DevTools.")
        }
    }

    public var snapshot: Snapshot { snapshotState.withValue { $0 } }

    public func clear() {
        queue.async {
            self.traffic.clear()
            self.publish(self.snapshot.status, ended: self.ended)
        }
    }

    public func stop() { queue.async { self.close("Chrome capture stopped.") } }

    private func readMessages() {
        var buffer = [UInt8](repeating: 0, count: 32_768)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(incoming, $0.baseAddress, $0.count) }
        if count < 0 && errno == EINTR { return }
        guard count > 0 else {
            close("Chrome closed the capture connection.")
            reader.cancel()
            return
        }
        var start = 0
        for end in buffer[..<count].indices where buffer[end] == 0 {
            append(buffer[start..<end])
            if !droppingFrame { receive(frame) }
            frame.removeAll(keepingCapacity: true)
            droppingFrame = false
            start = end + 1
        }
        append(buffer[start..<count])
    }

    private func append(_ bytes: ArraySlice<UInt8>) {
        guard !droppingFrame else { return }
        guard frame.count + bytes.count <= 262_144 else {
            // Large messages can carry inline data, request bodies or raw headers.
            frame.removeAll(keepingCapacity: true)
            droppingFrame = true
            return
        }
        frame.append(contentsOf: bytes)
    }

    private func receive(_ data: Data) {
        guard !stopping, let packet = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = packet["id"] as? Int {
            guard let result = packet["result"] as? [String: Any] else {
                close("Chrome refused to initialize capture.")
                return
            }
            switch id {
            case 1:
                let tabs = result["targetInfos"] as? [[String: Any]] ?? []
                if let tab = tabs.first(where: { $0["type"] as? String == "page" && $0["url"] as? String == "about:blank" }),
                   let targetID = tab["targetId"] as? String {
                    attach(to: targetID)
                } else {
                    send(id: 6, method: "Target.createTarget", parameters: ["url": "about:blank"])
                }
            case 6:
                guard let targetID = result["targetId"] as? String else {
                    close("Chrome did not create an inspection tab.")
                    return
                }
                attach(to: targetID)
            case 2:
                guard let id = result["sessionId"] as? String else {
                    close("Chrome did not attach to the inspection tab.")
                    return
                }
                sessionID = id
                send(id: 3, method: "Network.enable", parameters: ["maxPostDataSize": 0], session: id)
            case 3:
                send(id: 4, method: "Page.navigate", parameters: ["url": pageURL], session: sessionID)
            case 4:
                let status = result["errorText"] == nil ? "Capturing the inspection tab." : "Page load failed. Capture is active."
                publish(status)
            default: break
            }
            return
        }
        guard let method = packet["method"] as? String, let parameters = packet["params"] as? [String: Any] else { return }
        if method == "Target.detachedFromTarget", let detached = parameters["sessionId"] as? String, detached == sessionID {
            close("The Chrome inspection tab was closed.")
        } else if let sessionID, packet["sessionId"] as? String == sessionID {
            traffic.receive(method, parameters: parameters)
            publish(snapshot.status)
        }
    }

    private func attach(to targetID: String) {
        send(id: 2, method: "Target.attachToTarget", parameters: ["targetId": targetID, "flatten": true])
    }

    private func send(id: Int, method: String, parameters: [String: Any] = [:], session: String? = nil) {
        guard !ended else { return }
        var message: [String: Any] = ["id": id, "method": method, "params": parameters]
        if let session { message["sessionId"] = session }
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0)
        let count = data.withUnsafeBytes { Darwin.write(outgoing, $0.baseAddress, $0.count) }
        if count != data.count, !stopping { close("Could not communicate with the Chrome capture session.") }
    }

    private func close(_ status: String) {
        guard !stopping, !ended else { return }
        stopping = true
        publish(status)
        send(id: 5, method: "Browser.close")
        queue.asyncAfter(deadline: .now() + .seconds(3)) { [weak self] in
            guard let self, !self.ended else { return }
            kill(self.child, SIGTERM)
        }
        queue.asyncAfter(deadline: .now() + .seconds(6)) { [weak self] in
            guard let self, !self.ended else { return }
            kill(self.child, SIGKILL)
        }
    }

    private func finish() {
        guard !ended else { return }
        ended = true
        reader.cancel()
        processMonitor.cancel()
        Darwin.close(incoming)
        Darwin.close(outgoing)
        var waitStatus: Int32 = 0
        while waitpid(child, &waitStatus, 0) < 0 && errno == EINTR {}
        try? FileManager.default.removeItem(at: profile)
        publish(stopping ? snapshot.status : "Chrome capture ended.", ended: true)
    }

    private func publish(_ status: String, ended: Bool = false) {
        snapshotState.withValue {
            $0 = Snapshot(exchanges: traffic.exchanges.reversed(), status: status, ended: ended)
        }
    }
}
#endif
