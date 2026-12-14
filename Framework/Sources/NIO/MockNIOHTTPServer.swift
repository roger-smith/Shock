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
    
    private let responseFactory: MockHTTPResponseFactory
    private let router = MockNIOHTTPRouter()
    private let configuration = NIOLockedValueBox(Configuration())
    
    var notFoundHandler: HandlerClosure? {
        get { configuration.withLockedValue { $0.notFoundHandler } }
        set { configuration.withLockedValue { $0.notFoundHandler = newValue } }
    }
    
    init(responseFactory: MockHTTPResponseFactory) {
        self.responseFactory = responseFactory
        super.init()
    }
    
    func start(_ port: Int, forceIPv4: Bool, priority: DispatchQoS.QoSClass) throws {
        try start(port) { (channel) -> EventLoopFuture<Void> in
            channel.pipeline.configureHTTPServerPipeline(withErrorHandling: true).flatMap {
                // One handler per connection, kept local: connections are set up concurrently on
                // different event loop threads, so storing it in a shared property raced and over-released it
                let configuration = self.configuration.withLockedValue { $0 }
                let httpHandler = MockNIOHTTPHandler(responseFactory: self.responseFactory,
                                                     router: self.router,
                                                     middleware: configuration.middleware,
                                                     notFoundHandler: configuration.notFoundHandler)
                return channel.pipeline.addHandler(httpHandler)
            }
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
    var eventLoop: EventLoop
    var path: String
    var queryParams: [(String, String)]
    var method: String
    var headers: [String: String]
    var body: [UInt8]
    var address: String?
    var params: [String: String]
}

struct RouteHandlerMapping {
    let route: MockHTTPRoute
    let handler: HandlerClosure
}

/// Shared by every connection, and tests can register routes mid-test, so the routes are only read and written under a lock
final class MockNIOHTTPRouter: MockHttpRouter {
    private let routes = NIOLockedValueBox([MockHTTPMethod: [RouteHandlerMapping]]())
    
    var requiresRouteMiddleware: Bool {
        routes.withLockedValue { !$0.isEmpty }
    }
    
    func handlerForMethod(_ method: String, path: String, params: [String: String], headers: [String: String]) -> HandlerClosure? {
        guard let httpMethod = MockHTTPMethod(rawValue: method.uppercased()) else { return nil }
        let methodRoutes = routes.withLockedValue { $0[httpMethod] } ?? [RouteHandlerMapping]()
        for mapping in methodRoutes where mapping.route.matches(method: httpMethod, path: path, params: params, headers: headers) {
            return mapping.handler
        }
        return nil
    }
    
    func register(route: MockHTTPRoute, handler: HandlerClosure?) {
        guard let method = route.method, let urlPath = route.urlPath else { return }
        routes.withLockedValue { routes in
            var methodRoutes = routes[method] ?? [RouteHandlerMapping]()
            methodRoutes = methodRoutes.filter { existing in
                !existing.route.matches(
                    method: method,
                    path: urlPath,
                    params: route.query ?? [:],
                    headers: route.requestHeaders ?? [:]
                )
            }
            if let handler = handler {
                methodRoutes.append(RouteHandlerMapping(route: route, handler: handler))
            }
            routes[method] = methodRoutes
        }
    }
}
