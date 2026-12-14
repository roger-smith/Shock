//  Middleware.swift

import Foundation
import NIO

/// Route and not-found handlers run on the server's threads
public typealias HandlerClosure = @Sendable (MiddlewareRequestContext, MiddlewareResponseContext) -> Void

public protocol MiddlewareRequestContext: MockHttpRequest {
    var path: String { get }
    var queryParams: [(String, String)] { get }
    var method: String { get }
    var headers: [String: String] { get }
    var body: [UInt8] { get }
    var address: String? { get }
    var params: [String: String] { get }
}

public protocol MiddlewareResponseContext: AnyObject {
    var statusCode: Int { get set }
    var headers: [String: String] { get set }
    var responseBody: Data? { get set }
}

public protocol MiddlewareContext {
    var requestContext: MiddlewareRequestContext { get }
    var responseContext: MiddlewareResponseContext { get }
    var notFoundHandler: HandlerClosure? { get }
    var next: () -> Void { get }
}

/// Middleware is shared by every connection, which the server handles on several threads
public protocol Middleware: Sendable {
    func execute(withContext context: MiddlewareContext)
}

class MiddlewareService {
    
    private struct _MiddlewareRequestContext: MiddlewareRequestContext, MockHttpRequest {
        let path: String
        let queryParams: [(String, String)]
        let method: String
        let headers: [String: String]
        let body: [UInt8]
        let address: String?
        let params: [String: String]
        
        init(request: MockNIOHTTPRequest) {
            self.path = request.path
            self.queryParams = request.queryParams
            self.method = request.method
            self.headers = request.headers
            self.body = request.body
            self.address = request.address
            self.params = request.params
        }
    }
    
    
    private struct _MiddlewareContext: MiddlewareContext {
        let requestContext: MiddlewareRequestContext
        let responseContext: MiddlewareResponseContext
        let notFoundHandler: HandlerClosure?
        let next: () -> Void
    }
    
    private let middleware: [Middleware]
    private let notFoundHandler: HandlerClosure?

    init(middleware: [Middleware], notFoundHandler: HandlerClosure?) {
        self.middleware = middleware
        self.notFoundHandler = notFoundHandler
    }
    
    /// Runs on the connection's event loop, which owns the request and response for its whole lifetime
    func executeAll(forRequest request: MockNIOHTTPRequest) -> MiddlewareContext {
        // MockMiddlewareResponseContext is a reference type that is updated across the registered middlewares
        let responseContext = MockMiddlewareResponseContext()
        let requestContext = _MiddlewareRequestContext(request: request)
        return execute(fromIndex: 0, requestContext: requestContext, responseContext: responseContext)
    }
    
    @discardableResult
    private func execute(fromIndex index: Int, requestContext: MiddlewareRequestContext, responseContext: MiddlewareResponseContext) -> MiddlewareContext {
        let context = _MiddlewareContext(requestContext: requestContext,
                                         responseContext: responseContext,
                                         notFoundHandler: notFoundHandler) {
            if index + 1 < self.middleware.count {
                self.execute(fromIndex: index + 1, requestContext: requestContext, responseContext: responseContext)
            }
        }
        
        if middleware.indices.contains(index) {
            middleware[index].execute(withContext: context)
        }
        
        return context
    }
}

final class MockMiddlewareResponseContext: MiddlewareResponseContext {
    var statusCode: Int = 0
    var headers: [String: String] = [:]
    var responseBody: Data?
    /// Set by timeout routes: send nothing and close the connection after this long, so the client times out first
    var closeAfter: TimeAmount?
}
