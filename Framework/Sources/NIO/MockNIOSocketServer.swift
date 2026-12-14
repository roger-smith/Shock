//  MockNIOSocketServer.swift

import Foundation
import NIO
import NIOHTTP1

class MockNIOSocketServer: MockNIOBaseServer {
    
    var socketDataHandler: MockNIOSocketHandler.SocketDataHandler?
    var loggingClosure: MockNIOSocketHandler.LoggingClosure?
    
    func start(_ port: Int) throws {
        let socketDataHandler = self.socketDataHandler
        let loggingClosure = self.loggingClosure
        try start(port) { (channel) -> EventLoopFuture<Void> in
            // Ensure we don't read faster than we can write by adding the BackPressureHandler into the pipeline.
            // The initializer runs on the channel's event loop, so add both handlers synchronously there.
            channel.eventLoop.makeCompletedFuture(withResultOf: {
                try channel.pipeline.syncOperations.addHandlers(
                    BackPressureHandler(),
                    MockNIOSocketHandler(dataHandler: socketDataHandler, loggingClosure: loggingClosure)
                )
            })
        }
    }
}
