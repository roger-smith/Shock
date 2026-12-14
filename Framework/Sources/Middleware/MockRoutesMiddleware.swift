//  MockRoutesMiddleware.swift

import Foundation

struct MockRoutesMiddleware: Middleware {
        
    let router: MockNIOHTTPRouter
    
    init(router: MockNIOHTTPRouter) {
        self.router = router
    }
    
    func execute(withContext context: MiddlewareContext) {
        
        guard let handler = router.handlerForMethod(context.requestContext.method,
                                                    path: context.requestContext.path,
                                                    params: context.requestContext.params,
                                                    headers: context.requestContext.headers) else {
            context.notFoundHandler?(context.requestContext, context.responseContext)
            return context.next()
        }
        
        handler(context.requestContext, context.responseContext)
        context.next()
    }
}
