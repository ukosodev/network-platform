import Foundation
import NetworkCore

@main
struct NetworkLab {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        #if os(macOS)
        if arguments.first == "mock-serve" {
            guard arguments.count == 2 else { fail("Usage: network-lab mock-serve <mocks.json>", code: 64) }
            do {
                let server = try StandaloneMockServer(file: URL(fileURLWithPath: arguments[1]))
                FileHandle.standardOutput.write(Data((server.address + "\n").utf8))
                withExtendedLifetime(server) { DispatchSemaphore(value: 0).wait() }
            } catch { fail(error.localizedDescription, code: 1) }
            return
        }
        if arguments.first == "api-run" {
            do {
                let result = try runAPICollection(Array(arguments.dropFirst()))
                if result != 0 { exit(result) }
            } catch { fail(error.localizedDescription, code: 1) }
            return
        }
        if arguments.first == "mobile-probe" {
            do { try probeMobileHTTPS(Array(arguments.dropFirst())) }
            catch { fail(error.localizedDescription, code: 1) }
            return
        }
        if arguments.first == "mobile-run" || arguments.first == "mobile-compare" {
            do {
                let args = Array(arguments.dropFirst())
                let result = arguments.first == "mobile-run" ? try runMobilePlan(args) : try compareMobilePlans(args)
                if result != 0 { exit(result) }
            } catch { fail(error.localizedDescription, code: 1) }
            return
        }
        if arguments.first == "mobile-check" {
            checkMobileScenario(Array(arguments.dropFirst()))
            return
        }
        if arguments.first == "mobile-record" {
            do {
                let result = try recordMobileScenario(Array(arguments.dropFirst()))
                if result != 0 { exit(result) }
            } catch { fail(error.localizedDescription, code: 1) }
            return
        }
        #endif
        guard arguments.isEmpty || arguments == ["--no-transform"] else {
            fail("Usage: network-lab [--no-transform]", code: 64)
        }
        do {
            let result = try SyntheticLab.run(transform: arguments.isEmpty)
            for record in result.records {
                print("\(record.method) \(record.path)  \(record.status)  \(record.elapsedMilliseconds) ms  \(record.responseBytes) B")
            }
            print(result.transformedBody, terminator: "")
        } catch {
            fail(error.localizedDescription, code: 1)
        }
    }

    #if os(macOS)
    private static func runAPICollection(_ args: [String]) throws -> Int32 {
        let usage = "Usage: network-lab api-run <collection.json> [--origin <http-or-https-origin>] [--junit <results.xml>]"
        guard let file = args.first, [1, 3, 5].contains(args.count) else { fail(usage, code: 64) }
        var origin: ProxyOrigin?
        var junitFile: URL?
        for index in stride(from: 1, to: args.count, by: 2) {
            switch args[index] {
            case "--origin" where origin == nil: origin = try ProxyOrigin(args[index + 1])
            case "--junit" where junitFile == nil: junitFile = URL(fileURLWithPath: args[index + 1])
            default: fail(usage, code: 64)
            }
        }
        let suite = try APICollection.read(from: URL(fileURLWithPath: file))
        let results = try suite.run(originOverride: origin)
        if let junitFile { try suite.junit(for: results).write(to: junitFile, options: .atomic) }
        for result in results {
            let status = result.status.map { " · HTTP \($0)" } ?? ""
            if let failure = result.failure {
                print("FAIL \(result.name)\(status) · \(failure)")
            } else {
                print("PASS \(result.name)\(status)")
            }
        }
        return results.contains(where: { $0.failure != nil }) ? 1 : 0
    }

    private static func probeMobileHTTPS(_ args: [String]) throws {
        guard args.count == 2, let target = URLComponents(string: args[0]), target.scheme == "https",
              target.host != nil, target.user == nil, target.password == nil, target.fragment == nil else {
            fail("Usage: network-lab mobile-probe <https-url> <public-test-ca.pem>", code: 64)
        }
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["NETWORK_LAB_PROXY_PORT"].flatMap(UInt16.init), port > 0 else {
            throw ProxyError.invalidRule("Run the HTTPS probe within an active mobile test session.")
        }
        let password = environment["NETWORK_LAB_PROXY_PASSWORD"] ?? ""
        guard password.utf8.count <= 128, password.utf8.allSatisfy({ (48...57).contains($0) ||
            (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }) else {
            throw ProxyError.invalidRule("The proxy credential has an invalid format.")
        }
        let input = Pipe()
        if !password.isEmpty {
            try input.fileHandleForWriting.write(contentsOf: Data("proxy-user = \"\(DevelopmentProxy.username):\(password)\"\n".utf8))
        }
        try input.fileHandleForWriting.close()
        let output = Pipe()
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-q", "--silent", "--config", "-", "--globoff", "--max-time", "10", "--noproxy", "",
            "--proto", "=https", "--proxy", "http://127.0.0.1:\(port)", "--proxy-basic", "--cacert", args[1],
            "--output", "/dev/null", "--write-out", "%{http_connect} %{http_code}", "--url", args[0]]
        curl.environment = [:]
        curl.standardInput = input
        curl.standardOutput = output
        curl.standardError = FileHandle.nullDevice
        try curl.run()
        curl.waitUntilExit()
        let codes = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: " ")
        let tunnel = codes.first.flatMap { Int($0) } ?? 0
        let status = codes.last.flatMap { Int($0) } ?? 0
        switch (tunnel, curl.terminationStatus, status) {
        case (407, _, _): throw ProxyError.invalidRule("Proxy authentication failed (HTTP 407).")
        case (403, _, _): throw ProxyError.invalidRule("The HTTPS origin is outside the proxy session (HTTP 403).")
        case (_, 7, _): throw ProxyError.invalidRule("Could not connect to the proxy listener.")
        case (_, 60, _): throw ProxyError.invalidRule("The test client could not verify the proxy’s HTTPS leaf certificate.")
        case (_, 77, _): throw ProxyError.invalidRule("The public test CA file could not be loaded.")
        case (200, 0, 200...299): print("Proxy connection, authentication and HTTPS trust passed (HTTP \(status)).")
        case (200, 0, _): throw ProxyError.invalidRule("HTTPS validation completed and the endpoint returned HTTP \(status).")
        default: throw ProxyError.invalidRule("The HTTPS probe failed before receiving a valid response.")
        }
    }

    private static func runMobilePlan(_ args: [String]) throws -> Int32 {
        guard args.count >= 6, args[4] == "--" else {
            fail("Usage: network-lab mobile-run <plan.json> <ios|android> <app-version> <output.json> -- </absolute/test-command> [arguments…]", code: 64)
        }
        let plan = try MobileScenarioPlan.read(from: URL(fileURLWithPath: args[0]))
        return try recordMobileScenario([args[1], plan.name, args[2], plan.origin] + Array(args.dropFirst(3)), plan: plan)
    }

    private static func compareMobilePlans(_ args: [String]) throws -> Int32 {
        guard args.count == 3 else {
            fail("Usage: network-lab mobile-compare <plan.json> <baseline.json> <candidate.json>", code: 64)
        }
        let plan = try MobileScenarioPlan.read(from: URL(fileURLWithPath: args[0]))
        let baseline = try MobileScenario.read(from: URL(fileURLWithPath: args[1]))
        let candidate = try MobileScenario.read(from: URL(fileURLWithPath: args[2]))
        let origin = try ProxyOrigin(plan.origin).description
        guard !baseline.exchanges.isEmpty, !baseline.truncated,
              (baseline.exchanges + candidate.exchanges).allSatisfy({ $0.origin == origin }) else {
            throw ProxyError.invalidRule("Use a complete baseline and recordings for the scenario’s origin.")
        }
        for row in MobileScenario.compare(baseline: baseline, candidate: candidate, plan: plan) {
            let change = row.isNewEndpoint ? "new" : "\(row.extraCalls) extra calls"
            print("\(row.endpoint.method) \(row.endpoint.path) \(change), response bytes Δ \(row.responseBytesDelta), max ms Δ \(row.latencyDelta)")
        }
        return reportBudget(plan.budget, scenario: candidate)
    }

    private static func reportBudget(_ budget: MobileScenarioPlan.Budget, scenario: MobileScenario) -> Int32 {
        let violations = budget.violations(in: scenario)
        for violation in violations {
            FileHandle.standardError.write(Data((violation + "\n").utf8))
        }
        return violations.isEmpty ? 0 : 1
    }

    private static func recordMobileScenario(_ args: [String], plan: MobileScenarioPlan? = nil) throws -> Int32 {
        guard args.count >= 7, args[5] == "--", args[6].hasPrefix("/"),
              let platform = MobileScenario.Platform.allCases.first(where: { $0.rawValue.lowercased() == args[0] }) else {
            fail("Usage: network-lab mobile-record <ios|android> <scenario> <app-version> <origin> <output.json> -- </absolute/test-command> [arguments…]", code: 64)
        }
        let origin = try ProxyOrigin(args[3])
        var environment = ProcessInfo.processInfo.environment
        let identityPath = environment.removeValue(forKey: "NETWORK_LAB_TLS_IDENTITY")
        let password = environment.removeValue(forKey: "NETWORK_LAB_TLS_PASSWORD")
        let upstreamCA = environment.removeValue(forKey: "NETWORK_LAB_UPSTREAM_CA")
        var tls: [ProxyOrigin: ProxyTLSConfiguration] = [:]
        if origin.scheme == "https" {
            guard let identityPath, let password else { throw ProxyError.invalidTLSIdentity }
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: identityPath))
            defer { try? file.close() }
            let data = try file.read(upToCount: 131_073) ?? Data()
            tls[origin] = ProxyTLSConfiguration(identity: data, password: password, upstreamCAFile: upstreamCA)
        }
        let proxy = try DevelopmentProxy(origins: [origin], tls: tls)
        defer { proxy.stop() }
        environment.removeValue(forKey: "NETWORK_LAB_SCENARIO_LINK")
        if let plan {
            try proxy.beginMobileScenario(plan: plan, platform: platform, appVersion: args[2])
            environment["NETWORK_LAB_SCENARIO_LINK"] = plan.link
        } else {
            try proxy.beginMobileScenario(name: args[1], platform: platform, appVersion: args[2])
        }
        environment["NETWORK_LAB_PROXY_HOST"] = platform == .android ? "10.0.2.2" : "127.0.0.1"
        environment["NETWORK_LAB_PROXY_PORT"] = String(proxy.port)
        environment["NETWORK_LAB_PROXY_USER"] = DevelopmentProxy.username
        environment["NETWORK_LAB_PROXY_PASSWORD"] = proxy.password

        let test = Process()
        test.executableURL = URL(fileURLWithPath: args[6])
        test.arguments = Array(args.dropFirst(7))
        test.environment = environment
        try test.run()
        test.waitUntilExit()

        guard let scenario = proxy.finishMobileScenario() else { throw ProxyError.busy }
        try scenario.export().write(to: URL(fileURLWithPath: args[4]), options: .atomic)
        print("Recorded \(scenario.exchanges.count) requests\(scenario.truncated ? " (recording limit reached)" : "").")
        let testStatus = test.terminationReason == .exit ? test.terminationStatus : 1
        let budgetStatus = plan.map { reportBudget($0.budget, scenario: scenario) } ?? 0
        return testStatus != 0 ? testStatus : budgetStatus
    }

    private static func checkMobileScenario(_ args: [String]) {
        guard args.count == 4, let requestLimit = Int(args[1]), requestLimit > 0,
              let responseLimit = Int(args[2]), responseLimit > 0,
              let latencyLimit = Int64(args[3]), latencyLimit > 0 else {
            fail("Usage: network-lab mobile-check <scenario.json> <max-requests> <max-response-bytes> <max-request-ms>", code: 64)
        }
        do {
            let scenario = try MobileScenario.read(from: URL(fileURLWithPath: args[0]))
            guard !scenario.exchanges.isEmpty, !scenario.truncated else {
                fail("Mobile recording is empty or incomplete.", code: 1)
            }
            let responseBytes = scenario.exchanges.reduce(0) { $0 + $1.responseBytes }
            let slowest = scenario.exchanges.map(\.elapsedMilliseconds).max() ?? 0
            let count = scenario.exchanges.count
            let summary = "\(count)/\(requestLimit) requests, \(responseBytes)/\(responseLimit) response bytes, \(slowest)/\(latencyLimit) ms max"
            guard count <= requestLimit, responseBytes <= responseLimit, slowest <= latencyLimit else {
                fail("Mobile traffic exceeded its budget. \(summary)", code: 1)
            }
            print(summary)
        } catch { fail(error.localizedDescription, code: 1) }
    }
    #endif

    private static func fail(_ message: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(code)
    }
}
