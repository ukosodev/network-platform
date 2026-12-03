import Dispatch
import Foundation
import LoopbackSockets

enum LocalHTTP {
    static let headerLimit = 2_048
    static let responseLimit = 4_096
    static let timeout: Int32 = 1_000

    static func exchange(port: UInt16, request: String, deadline: Int64) throws -> Data {
        let socket = lab_connect(port, timeout)
        guard socket >= 0 else { throw LabError.connectionFailed }
        defer { lab_close(socket) }
        guard send(request, on: socket, deadline: deadline),
              let bytes = read(socket, deadline: deadline, requestHeadersOnly: false) else {
            throw LabError.exchangeFailed
        }
        return bytes
    }

    static func send(_ message: String, on socket: Int32, deadline: Int64) -> Bool {
        Data(message.utf8).withUnsafeBytes { bytes in
            lab_send(socket, bytes.baseAddress, bytes.count, deadline) == 0
        }
    }

    static func read(_ socket: Int32, deadline: Int64, requestHeadersOnly: Bool) -> Data? {
        let limit = requestHeadersOnly ? headerLimit : responseLimit
        let separator = Data([13, 10, 13, 10])
        var buffer = [UInt8](repeating: 0, count: 1_024)
        var message = Data()
        while message.count < limit {
            let capacity = min(buffer.count, limit - message.count)
            let count = buffer.withUnsafeMutableBytes { bytes in
                lab_receive(socket, bytes.baseAddress, capacity, deadline)
            }
            guard count >= 0 else { return nil }
            if count == 0 {
                return requestHeadersOnly ? nil : message
            }
            message.append(contentsOf: buffer.prefix(count))
            if requestHeadersOnly, let terminator = message.range(of: separator) {
                return terminator.upperBound == message.endIndex ? message : nil
            }
        }
        return nil
    }

    static func response(_ status: String, body: String = "", transformed: Bool = false) -> String {
        let marker = transformed ? "X-Network-Lab: transformed\r\n" : ""
        return "HTTP/1.1 \(status)\r\n\(marker)Content-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }
}

final class LocalListener: Sendable {
    let port: UInt16
    private let stopped = Locked(false)
    private let finished = DispatchGroup()

    init(port: UInt16 = 0, concurrency: Int = 1, timeout: Int32 = LocalHTTP.timeout,
         handler: @escaping @Sendable (Int32, Int64) -> Void) throws {
        var assignedPort: UInt16 = 0
        let listener = lab_listen_on(port, &assignedPort)
        guard listener >= 0 else { throw LabError.listenerFailed }
        self.port = assignedPort
        let stopped = self.stopped
        let finished = self.finished
        let available = DispatchSemaphore(value: concurrency)
        let idleWorkers = Locked(Array(0..<concurrency))
        let workers = (0..<concurrency).map { DispatchQueue(label: "network-lab.connection.\($0)") }
        finished.enter()
        DispatchQueue(label: "network-lab.listener").async {
            defer {
                lab_close(listener)
                finished.leave()
            }
            while !stopped.withValue({ $0 }) {
                guard available.wait(timeout: .now() + .milliseconds(50)) == .success else { continue }
                let socket = lab_accept(listener, 50)
                if socket < 0 {
                    available.signal()
                    continue
                }
                let deadline = lab_now_ms() + Int64(timeout)
                let worker = idleWorkers.withValue { $0.removeLast() }
                finished.enter()
                workers[worker].async {
                    defer {
                        lab_close(socket)
                        idleWorkers.withValue { $0.append(worker) }
                        available.signal()
                        finished.leave()
                    }
                    if !stopped.withValue({ $0 }) { handler(socket, deadline) }
                }
            }
        }
    }

    deinit {
        stop()
    }

    func stop() {
        stopped.withValue { $0 = true }
        finished.wait()
    }
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withValue<Result>(_ operation: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try operation(&value) }
    }
}
