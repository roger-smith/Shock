//  MockNIOBaseServer.swift

import Foundation
import NIO
import NIOConcurrencyHelpers

class MockNIOBaseServer {
    
    private let host = "localhost"
    // TODO: make this an option?
    private let allowHalfClosure = true
    
    /// The server channel and the connections it has accepted, so `stop()` can close them all
    private struct Channels {
        var server: Channel?
        var localAddress: String?
        var connections: [ObjectIdentifier: Channel] = [:]
        var isStopped = false
    }
    
    private let channels = NIOLockedValueBox(Channels())
    
    var localAddress: String? {
        channels.withLockedValue { $0.localAddress }
    }
    
    func start(_ port: Int, childChannelInitializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) throws {
        let channels = self.channels
        // Every server shares NIO's process-wide threads, so creating and stopping one per test starts no threads
        let socketBootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            // Specify backlog and enable SO_REUSEADDR for the server itself
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

            // Set the handlers that are applied to the accepted Channels
            .childChannelInitializer { channel in
                let accepted = channels.withLockedValue { channels in
                    guard !channels.isStopped else { return false }
                    channels.connections[ObjectIdentifier(channel)] = channel
                    return true
                }
                guard accepted else {
                    return channel.close()
                }
                channel.closeFuture.whenComplete { _ in
                    channels.withLockedValue { _ = $0.connections.removeValue(forKey: ObjectIdentifier(channel)) }
                }
                return childChannelInitializer(channel)
            }

            // Enable SO_REUSEADDR for the accepted Channels
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: allowHalfClosure)
        
        let channel = try socketBootstrap.bind(host: host, port: port).wait()
        
        guard let channelLocalAddress = channel.localAddress else {
            fatalError("Address was unable to bind. Please check that the socket was not closed or that the address family was understood.")
        }
        channels.withLockedValue {
            $0.localAddress = "\(channelLocalAddress)"
            $0.server = channel
            $0.isStopped = false
        }
    }
    
    /// Stops accepting connections and closes the open ones. Safe to call more than once.
    func stop() {
        let toClose = channels.withLockedValue { channels -> [Channel] in
            channels.isStopped = true
            let toClose = [channels.server].compactMap { $0 } + channels.connections.values
            channels.server = nil
            channels.connections = [:]
            return toClose
        }
        // Waiting on a NIO thread would deadlock it, so only wait when called from elsewhere, as tests do
        let canWait = MultiThreadedEventLoopGroup.currentEventLoop == nil
        for channel in toClose {
            if canWait {
                try? channel.close().wait()
            } else {
                channel.close(promise: nil)
            }
        }
    }
}
