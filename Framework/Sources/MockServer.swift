//  MockServer.swift

import Foundation
import NIO
import NIOConcurrencyHelpers

public class MockServer {
    
    /// The range in which to find a free port on which to launch the server
    private let portRange: ClosedRange<Int>
    
    private var httpServer: MockNIOHttpServer
    private var socketServer: MockNIOSocketServer?
    private let responseFactory: MockHTTPResponseFactory

    public var selectedHTTPPort = 0
    public var selectedSocketPort = 0
    
    public var loggingClosure: (@Sendable (String?) -> Void)?
    
    public enum MissingRouteHandlingPolicy: Sendable {
        case assert
        case return404
    }
    /// Read by the not-found handler on the server's threads
    private let missingRoutePolicy = NIOLockedValueBox(MissingRouteHandlingPolicy.return404)
    
    public var missingRouteHandlingPolicy: MissingRouteHandlingPolicy {
        get { missingRoutePolicy.withLockedValue { $0 } }
        set { missingRoutePolicy.withLockedValue { $0 = newValue } }
    }
    
    public convenience init(port: Int = 9000, bundle: Bundle = Bundle.main) {
        self.init(portRange: port...port, bundle: bundle)
    }
    
    public init(portRange: ClosedRange<Int>, bundle: Bundle = Bundle.main) {
        self.portRange = portRange
        self.responseFactory = MockHTTPResponseFactory(bundle: bundle)
        self.httpServer = MockNIOHttpServer()
    }
    
    // MARK: Server managements
    
    public func start(priority: DispatchQoS.QoSClass = .default) {
        var httpStarted = false
        let socketServerRequired = socketServer != nil
        var socketStarted = false
        for i in portRange {
            let proposedPort = i
            do {
                if !httpStarted {
                    try httpServer.start(proposedPort, forceIPv4: true, priority: priority)
                    selectedHTTPPort = proposedPort
                    httpStarted = true
                    loggingClosure?("SUCCESS: Opened HTTP server on port: \(i)")
                } else if !socketStarted && socketServerRequired {
                    try socketServer?.start(proposedPort)
                    selectedSocketPort = proposedPort
                    socketStarted = true
                    loggingClosure?("SUCCESS: Opened Socket server on port: \(i)")
                }
                if httpStarted && (socketStarted || !socketServerRequired) {
                    return
                }
            } catch _ {
                loggingClosure?("NOTE: Failed to open server on port: \(i), \(portRange.upperBound - i) remaining")
                continue
            }
        }
        loggingClosure?("""
ERROR: Failed to open server on port in range \(portRange.upperBound)...\(portRange.lowerBound).
Run `netstat -anptcp | grep LISTEN` to check which ports are in use.")
""")
    }
    
    public func stop() {
        httpServer.stop()
        socketServer?.stop()
        loggingClosure?("SUCCESS: Closed server on port: \(selectedHTTPPort)")
    }
    
    /// Indicates whether a 404 status should be sent for requests that do
    /// not have a matching route, alternatively an assertionFailure.
    public var shouldSendNotFoundForMissingRoutes: Bool {
        get {
            httpServer.notFoundHandler != nil
        }
        set {
            if newValue {
                let missingRoutePolicy = self.missingRoutePolicy
                httpServer.notFoundHandler = { request, response in
                    switch missingRoutePolicy.withLockedValue({ $0 }) {
                    case .assert:
                        assertionFailure("Not handled: \(request.method) \(request.path)")
                    case .return404:
                        response.statusCode = 404
                        response.responseBody = nil
                    }
                }
            } else {
                httpServer.notFoundHandler = nil
            }
        }
    }
    
    public var hostURL: String {
        "http://localhost:\(selectedHTTPPort)"
    }
    
    // MARK: Mock setup
    
    public func setup(route: MockHTTPRoute) {
        
        switch route {
        case .collection(let routes):
            routes.forEach { self.setup(route: $0) }
            return
        default:
            break
        }
        
        guard route.method != nil, route.urlPath != nil else {
            self.loggingClosure?("ERROR: route was missing a field")
            return
        }
        
        // Build the response now: route handlers run on the server's threads, and a route can't go there
        // because template data isn't Sendable. Routes never change, so every request gets the same response anyway
        let prepared = preparedResponse(for: route)
        httpServer.register(route: route) { _, response in
            if let closeAfter = prepared.closeAfter {
                (response as? MockMiddlewareResponseContext)?.closeAfter = closeAfter
                return
            }
            if let statusCode = prepared.statusCode {
                response.statusCode = statusCode
            }
            for (key, value) in prepared.headers {
                response.headers[key] = value
            }
            if prepared.setsBody {
                response.responseBody = prepared.body
            }
        }
    }
    
    private struct PreparedResponse: Sendable {
        var statusCode: Int?
        var headers: [String: String] = [:]
        var setsBody = false
        var body: Data?
        var closeAfter: TimeAmount?
    }
    
    private func preparedResponse(for route: MockHTTPRoute) -> PreparedResponse {
        switch route {
        case .redirect(_, let destination):
            return PreparedResponse(statusCode: 301, headers: ["Location": destination])
        case .timeout(_, _, let timeoutInSeconds):
            return PreparedResponse(closeAfter: .seconds(Int64(timeoutInSeconds)))
        default:
            break
        }
        
        var data: Data?
        if let filename = route.filename {
            if let templateInfo = route.templateInfo {
                data = responseFactory.response(withTemplateFileName: filename, data: templateInfo)
            } else {
                data = responseFactory.response(fromFileNamed: filename)
            }
        }
        return PreparedResponse(statusCode: route.statusCode ?? 0,
                                headers: route.responseHeaders ?? [:],
                                setsBody: true,
                                body: data)
    }
    
    public func setupSocket(route: MockSocketRoute) {
        guard selectedSocketPort == 0 else {
            self.loggingClosure?("Server socket already running")
            return
        }
        let socketServer = MockNIOSocketServer()
        socketServer.loggingClosure = loggingClosure
        socketServer.socketDataHandler = MockSocketResponseFactory().responseFromRoute(route: route)
        self.socketServer = socketServer
    }
    
    public func add(middleware: Middleware) {
        httpServer.add(middleware: middleware)
    }
}

// MARK: Utils

private func dictionary(from query: [(String, String)]) -> [String: String] {
    var dict = [String: String]()
    query.forEach { dict[$0.0] = $0.1 }
    return dict
}

public protocol CacheableRequest {
    var path: String { get }
    var queryParams: [(String, String)] { get }
    var method: String { get }
    var headers: [String: String] { get }
    var body: [UInt8] { get }
    var address: String? { get }
    var params: [String: String] { get }
}

fileprivate extension Dictionary where Key == String, Value == String {
    
    func contains(_ dictionary: [Key: Value], caseSensitive: Bool = true) -> Bool {
        for (key, value) in dictionary {
            let expectedValue = self[key] ?? self[key.lowercased()]
            if expectedValue != value {
                return false
            }
        }
        return true
    }
}
