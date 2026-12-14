//  MockNIOHTTPServer.swift

import Foundation
import NIO
import NIOConcurrencyHelpers
import NIOHTTP1

/// SwiftNIO implementation of mock HTTP server
class MockNIOHttpServer: MockNIOBaseServer, MockHttpServer {
    
    /// Tests change these while connections are handled on NIO's threads, so they're only read and written under a lock
    private struct Configuration {
        var middleware = [Middleware]()
        var notFoundHandler: HandlerClosure?
    }
    
    private let router = MockNIOHTTPRouter()
    private let configuration = NIOLockedValueBox(Configuration())
    
    var notFoundHandler: HandlerClosure? {
        get { configuration.withLockedValue { $0.notFoundHandler } }
        set { configuration.withLockedValue { $0.notFoundHandler = newValue } }
    }
    
    override init() {
        super.init()
    }
    
    func start(_ port: Int, forceIPv4: Bool, priority: DispatchQoS.QoSClass) throws {
        let router = self.router
        let configuration = self.configuration
        try start(port) { (channel) -> EventLoopFuture<Void> in
            // The initializer runs on the channel's event loop, so set up its pipeline synchronously there
            channel.eventLoop.makeCompletedFuture(withResultOf: {
                let current = configuration.withLockedValue { $0 }
                try channel.pipeline.syncOperations.configureHTTPServerPipeline(withErrorHandling: true)
                // One handler per connection: connections are set up concurrently on different event loop threads
                try channel.pipeline.syncOperations.addHandler(MockNIOHTTPHandler(router: router,
                                                                                  middleware: current.middleware,
                                                                                  notFoundHandler: current.notFoundHandler))
            })
        }
    }
    
    func register(route: MockHTTPRoute, handler: HandlerClosure?) {
        if let urlPath = route.urlPath, urlPath.isEmpty {
            return
        }
        router.register(route: route, handler: handler)
    }
    
    func add(middleware: Middleware) {
        configuration.withLockedValue { $0.middleware.append(middleware) }
    }
    
    func has<T>(middlewareOfType type: T.Type) -> Bool where T: Middleware {
        configuration.withLockedValue { $0.middleware.contains { $0 is T } }
    }
}

struct MockNIOHTTPRequest: MockHttpRequest {
    var path: String
    var queryParams: [(String, String)]
    var method: String
    var headers: [String: String]
    var body: [UInt8]
    var address: String?
    var params: [String: String]
}

/// The request half of a route, which is all the router needs to match requests.
/// Routes themselves can't cross threads: template routes hold `AnyHashable` values, which aren't Sendable
struct MockHTTPRouteKey: Sendable {
    private enum Kind: Sendable {
        case simple, custom, template, redirect, timeout
    }
    
    private let kind: Kind
    private let method: MockHTTPMethod
    private let urlPath: String
    private let query: [String: String]
    private let requestHeaders: [String: String]
    
    init?(route: MockHTTPRoute) {
        guard let method = route.method, let urlPath = route.urlPath else { return nil }
        switch route {
        case .simple: kind = .simple
        case .custom: kind = .custom
        case .template: kind = .template
        case .redirect: kind = .redirect
        case .timeout: kind = .timeout
        case .collection: return nil
        }
        self.method = method
        self.urlPath = urlPath
        self.query = route.query ?? [:]
        self.requestHeaders = route.requestHeaders ?? [:]
    }
    
    func matches(method: MockHTTPMethod, path: String, params: [String: String], headers: [String: String]) -> Bool {
        route.matches(method: method, path: path, params: params, headers: headers)
    }
    
    /// A route with only the request fields, so matching uses `MockHTTPRoute`'s own rules
    private var route: MockHTTPRoute {
        switch kind {
        case .simple:
            return .simple(method: method, urlPath: urlPath, code: 0, filename: nil)
        case .custom:
            return .custom(method: method, urlPath: urlPath, query: query, requestHeaders: requestHeaders, responseHeaders: [:], code: 0, filename: nil)
        case .template:
            return .template(method: method, urlPath: urlPath, code: 0, filename: nil, templateInfo: [:])
        case .redirect:
            return .redirect(urlPath: urlPath, destination: "")
        case .timeout:
            return .timeout(method: method, urlPath: urlPath, timeoutInSeconds: 0)
        }
    }
}

struct RouteHandlerMapping: Sendable {
    let key: MockHTTPRouteKey
    let handler: HandlerClosure
}

/// Shared by every connection, and tests can register routes mid-test, so the routes are only read and written under a lock
final class MockNIOHTTPRouter: MockHttpRouter, Sendable {
    private let routes = NIOLockedValueBox([MockHTTPMethod: [RouteHandlerMapping]]())
    
    var requiresRouteMiddleware: Bool {
        routes.withLockedValue { !$0.isEmpty }
    }
    
    func handlerForMethod(_ method: String, path: String, params: [String: String], headers: [String: String]) -> HandlerClosure? {
        guard let httpMethod = MockHTTPMethod(rawValue: method.uppercased()) else { return nil }
        let methodRoutes = routes.withLockedValue { $0[httpMethod] } ?? [RouteHandlerMapping]()
        for mapping in methodRoutes where mapping.key.matches(method: httpMethod, path: path, params: params, headers: headers) {
            return mapping.handler
        }
        return nil
    }
    
    func register(route: MockHTTPRoute, handler: HandlerClosure?) {
        guard let method = route.method, let urlPath = route.urlPath, let key = MockHTTPRouteKey(route: route) else { return }
        let query = route.query ?? [:]
        let requestHeaders = route.requestHeaders ?? [:]
        routes.withLockedValue { routes in
            var methodRoutes = routes[method] ?? [RouteHandlerMapping]()
            methodRoutes = methodRoutes.filter { existing in
                !existing.key.matches(
                    method: method,
                    path: urlPath,
                    params: query,
                    headers: requestHeaders
                )
            }
            if let handler = handler {
                methodRoutes.append(RouteHandlerMapping(key: key, handler: handler))
            }
            routes[method] = methodRoutes
        }
    }
}
