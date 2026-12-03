import Foundation
import Testing
@testable import NetworkCore

@Test func capturesAndTransformsSyntheticResponse() throws {
    let result = try SyntheticLab.run()
    let record = try #require(result.records.first)
    #expect(result.records.count == 1)
    #expect(record.method == "GET")
    #expect(record.path == "/fixture")
    #expect(record.status == 200)
    #expect(record.responseBytes == result.transformedBody.utf8.count)
    #expect(record.elapsedMilliseconds >= 0)
    #expect(result.originalBody == SyntheticLab.original)
    #expect(result.transformedBody == SyntheticLab.transformed)
}

@Test func canDisableTransformation() throws {
    let result = try SyntheticLab.run(transform: false)
    #expect(result.transformedBody == result.originalBody)
}

@Test func rejectsUnsupportedRequestsWithoutRecordingTraffic() throws {
    try SyntheticLab.withSession(transform: true) { client, records in
        let allowed = client.authorizedRequest
        let denied = [
            allowed.replacingOccurrences(of: "Proxy-Authorization: Bearer \(client.token)\r\n", with: ""),
            SyntheticLab.Client.request(token: "wrong-token"),
            allowed.replacingOccurrences(of: "fixture.invalid", with: "example.invalid"),
            allowed.replacingOccurrences(of: "GET ", with: "CONNECT "),
            allowed.replacingOccurrences(of: "/fixture", with: "/other"),
            allowed.replacingOccurrences(of: "/fixture", with: "/fixture?marker=discard"),
            allowed.replacingOccurrences(of: "Connection: close", with: "Cookie: marker=discard"),
            allowed.replacingOccurrences(of: "Connection: close", with: "Content-Length: 1")
        ]
        let forbidden = Data(LocalHTTP.response("403 Forbidden").utf8)
        for request in denied {
            #expect(try client.exchange(request) == forbidden)
        }
        #expect(records.withValue { $0.isEmpty })
        let response = try client.exchange(allowed)
        #expect(String(decoding: response, as: UTF8.self).contains("X-Network-Lab: transformed"))
        #expect(records.withValue { $0.count } == 1)
    }
}

@Test func limitsRetainedMetadata() throws {
    try SyntheticLab.withSession(transform: false) { client, records in
        _ = try client.exchange(client.authorizedRequest)
        let firstID = records.withValue { $0.first?.id }
        for _ in 0..<SyntheticLab.metadataLimit {
            _ = try client.exchange(client.authorizedRequest)
        }
        #expect(records.withValue { $0.count } == SyntheticLab.metadataLimit)
        #expect(records.withValue { $0.first?.id } != firstID)
    }
}

@Test func closesRelayAtEndOfSession() throws {
    let client = try SyntheticLab.withSession(transform: false) { client, _ in client }
    #expect(throws: LabError.connectionFailed) {
        try client.exchange(client.authorizedRequest)
    }
}

@Test func timesOutAnIncompleteRequestAndAcceptsTheNextClient() throws {
    try SyntheticLab.withSession(transform: false) { client, records in
        let incomplete = try client.exchange("GET ")
        #expect(incomplete.isEmpty)
        #expect(records.withValue { $0.isEmpty })
        let reply = try client.exchange(client.authorizedRequest)
        #expect(reply == Data(LocalHTTP.response("200 OK", body: SyntheticLab.original).utf8))
    }
}
