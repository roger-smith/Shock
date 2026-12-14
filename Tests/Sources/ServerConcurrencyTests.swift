//  ServerConcurrencyTests.swift

import Shock
import XCTest

/// Covers the server's threading and lifecycle: run with `swift test --sanitize=thread` to catch data races
class ServerConcurrencyTests: XCTestCase {

    private let session = URLSession(configuration: .ephemeral)

    private func makeServer(portRange: ClosedRange<Int> = 9100...9199) -> MockServer {
        let server = MockServer(portRange: portRange, bundle: Bundle.module)
        server.start()
        XCTAssertNotEqual(server.selectedHTTPPort, 0)
        return server
    }

    /// Pass `newConnection` to open a fresh connection rather than reuse one, which spreads requests across the server's threads
    private func statusCode(_ server: MockServer, path: String, method: String = "GET", timeout: TimeInterval = 5, newConnection: Bool = false) async throws -> Int {
        var request = URLRequest(url: URL(string: "\(server.hostURL)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = timeout
        let session = newConnection ? URLSession(configuration: .ephemeral) : self.session
        defer { if newConnection { session.finishTasksAndInvalidate() } }
        let (_, response) = try await session.data(for: request)
        return (response as! HTTPURLResponse).statusCode
    }

    func testRoutesCanBeRegisteredWhileRequestsAreInFlight() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.setup(route: .simple(method: .get, urlPath: "/simple", code: 200, filename: "testSimpleRoute.txt"))

        try await withThrowingTaskGroup(of: Int.self) { group in
            let requestsFinished = Flag()
            group.addTask {
                var index = 0
                while !requestsFinished.isSet {
                    server.setup(route: .simple(method: .get, urlPath: "/extra/\(index % 20)", code: 200, filename: "testSimpleRoute.txt"))
                    index += 1
                }
                return 200
            }
            group.addTask {
                defer { requestsFinished.set() }
                for _ in 0..<50 {
                    let code = try await self.statusCode(server, path: "/simple", newConnection: true)
                    XCTAssertEqual(code, 200)
                }
                return 200
            }
            for try await code in group {
                XCTAssertEqual(code, 200)
            }
        }
    }

    func testMiddlewareAndNotFoundHandlingCanChangeWhileRequestsAreInFlight() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.setup(route: .simple(method: .get, urlPath: "/simple", code: 200, filename: "testSimpleRoute.txt"))

        try await withThrowingTaskGroup(of: Int.self) { group in
            let requestsFinished = Flag()
            group.addTask {
                var index = 0
                while !requestsFinished.isSet {
                    // Middleware runs recursively, so keep the chain short
                    if index < 20 {
                        server.add(middleware: ClosureMiddleware { _, _, next in next() })
                    }
                    server.shouldSendNotFoundForMissingRoutes = index.isMultiple(of: 2)
                    index += 1
                }
                return 200
            }
            group.addTask {
                defer { requestsFinished.set() }
                for _ in 0..<50 {
                    let code = try await self.statusCode(server, path: "/simple", newConnection: true)
                    XCTAssertEqual(code, 200)
                }
                return 200
            }
            for try await code in group {
                XCTAssertEqual(code, 200)
            }
        }
    }

    func testTimeoutRouteDoesNotHoldUpOtherRequests() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.setup(route: .timeout(method: .get, urlPath: "/slow", timeoutInSeconds: 3))
        server.setup(route: .simple(method: .get, urlPath: "/simple", code: 200, filename: "testSimpleRoute.txt"))

        // Each slow request takes up one of the server's threads for 3 seconds if the delay blocks it
        let slowRequests = (0..<4).map { _ in
            Task { try await self.statusCode(server, path: "/slow", timeout: 1, newConnection: true) }
        }
        try await Task.sleep(for: .milliseconds(200))
        let start = Date()
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<40 {
                group.addTask { try await self.statusCode(server, path: "/simple", timeout: 2, newConnection: true) }
            }
            for try await code in group {
                XCTAssertEqual(code, 200)
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)

        for slowRequest in slowRequests {
            do {
                let code = try await slowRequest.value
                XCTFail("Expected the timeout route to time out, got \(code)")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .timedOut)
            }
        }
    }

    func testStopCanBeCalledTwice() {
        let server = makeServer()
        server.stop()
        server.stop()
    }

    func testPortIsFreeAgainAfterStop() {
        let first = makeServer(portRange: 9200...9200)
        first.stop()

        let second = makeServer(portRange: 9200...9200)
        defer { second.stop() }
        XCTAssertEqual(second.selectedHTTPPort, 9200)
    }

    func testStoppingOneServerLeavesOthersRunning() async throws {
        let first = makeServer()
        let second = makeServer()
        defer { second.stop() }
        second.setup(route: .simple(method: .get, urlPath: "/simple", code: 200, filename: "testSimpleRoute.txt"))

        first.stop()

        let code = try await statusCode(second, path: "/simple")
        XCTAssertEqual(code, 200)
    }

    func testUnhandledRouteGets404WithoutNotFoundHandling() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.shouldSendNotFoundForMissingRoutes = false

        let code = try await statusCode(server, path: "/missing", timeout: 2)
        XCTAssertEqual(code, 404)
    }

    func testUnsupportedMethodGets404() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.shouldSendNotFoundForMissingRoutes = true

        let code = try await statusCode(server, path: "/simple", method: "OPTIONS", timeout: 2)
        XCTAssertEqual(code, 404)
    }
}

/// A thread-safe flag the tests use to stop a background loop
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set() { lock.withLock { value = true } }
}
