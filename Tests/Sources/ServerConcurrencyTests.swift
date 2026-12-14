//  ServerConcurrencyTests.swift

import os
import Shock
import XCTest

/// Covers the server's threading and lifecycle: run with `swift test --sanitize=thread` to catch data races
@MainActor
class ServerConcurrencyTests: XCTestCase {

    private nonisolated static let session = URLSession(configuration: .ephemeral)

    private func makeServer(portRange: ClosedRange<Int> = 9100...9199) -> MockServer {
        let server = MockServer(portRange: portRange, bundle: Bundle.module)
        server.start()
        XCTAssertNotEqual(server.selectedHTTPPort, 0)
        return server
    }

    /// Pass `newConnection` to open a fresh connection rather than reuse one, which spreads requests across the server's threads
    private nonisolated static func statusCode(_ hostURL: String, path: String, method: String = "GET", timeout: TimeInterval = 5, newConnection: Bool = false) async throws -> Int {
        var request = URLRequest(url: URL(string: "\(hostURL)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = timeout
        let session = newConnection ? URLSession(configuration: .ephemeral) : Self.session
        defer { if newConnection { session.finishTasksAndInvalidate() } }
        let (_, response) = try await session.data(for: request)
        return (response as! HTTPURLResponse).statusCode
    }

    /// Sends requests on fresh connections, from off the main actor, until they're all done
    private nonisolated static func sendRequests(_ count: Int, to hostURL: String, path: String) async throws -> [Int] {
        var codes = [Int]()
        for _ in 0..<count {
            codes.append(try await statusCode(hostURL, path: path, newConnection: true))
        }
        return codes
    }

    func testRoutesCanBeRegisteredWhileRequestsAreInFlight() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.setup(route: .simple(method: .get, urlPath: "/simple", code: 200, filename: "testSimpleRoute.txt"))

        let hostURL = server.hostURL
        let requestsFinished = OSAllocatedUnfairLock(initialState: false)
        let requests = Task.detached {
            defer { requestsFinished.withLock { $0 = true } }
            return try await Self.sendRequests(50, to: hostURL, path: "/simple")
        }
        var index = 0
        while !requestsFinished.withLock({ $0 }) {
            server.setup(route: .simple(method: .get, urlPath: "/extra/\(index % 20)", code: 200, filename: "testSimpleRoute.txt"))
            index += 1
            await Task.yield()
        }
        let codes = try await requests.value
        XCTAssertEqual(codes, Array(repeating: 200, count: 50))
    }

    func testMiddlewareAndNotFoundHandlingCanChangeWhileRequestsAreInFlight() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.setup(route: .simple(method: .get, urlPath: "/simple", code: 200, filename: "testSimpleRoute.txt"))

        let hostURL = server.hostURL
        let requestsFinished = OSAllocatedUnfairLock(initialState: false)
        let requests = Task.detached {
            defer { requestsFinished.withLock { $0 = true } }
            return try await Self.sendRequests(50, to: hostURL, path: "/simple")
        }
        var index = 0
        while !requestsFinished.withLock({ $0 }) {
            // Middleware runs recursively, so keep the chain short
            if index < 20 {
                server.add(middleware: ClosureMiddleware { _, _, next in next() })
            }
            server.shouldSendNotFoundForMissingRoutes = index.isMultiple(of: 2)
            index += 1
            await Task.yield()
        }
        let codes = try await requests.value
        XCTAssertEqual(codes, Array(repeating: 200, count: 50))
    }

    func testTimeoutRouteDoesNotHoldUpOtherRequests() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.setup(route: .timeout(method: .get, urlPath: "/slow", timeoutInSeconds: 3))
        server.setup(route: .simple(method: .get, urlPath: "/simple", code: 200, filename: "testSimpleRoute.txt"))
        let hostURL = server.hostURL

        // Each slow request takes up one of the server's threads for 3 seconds if the delay blocks it
        let slowRequests = (0..<4).map { _ in
            Task.detached { try await Self.statusCode(hostURL, path: "/slow", timeout: 1, newConnection: true) }
        }
        try await Task.sleep(for: .milliseconds(200))
        let start = Date()
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<40 {
                group.addTask { try await Self.statusCode(hostURL, path: "/simple", timeout: 2, newConnection: true) }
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

        let code = try await Self.statusCode(second.hostURL, path: "/simple")
        XCTAssertEqual(code, 200)
    }

    func testUnhandledRouteGets404WithoutNotFoundHandling() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.shouldSendNotFoundForMissingRoutes = false

        let code = try await Self.statusCode(server.hostURL, path: "/missing", timeout: 2)
        XCTAssertEqual(code, 404)
    }

    func testUnsupportedMethodGets404() async throws {
        let server = makeServer()
        defer { server.stop() }
        server.shouldSendNotFoundForMissingRoutes = true

        let code = try await Self.statusCode(server.hostURL, path: "/simple", method: "OPTIONS", timeout: 2)
        XCTAssertEqual(code, 404)
    }
}
