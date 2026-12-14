//  MockSocketRoute.swift

import Foundation

public enum MockSocketRoute: Sendable {
    public typealias LogStashEchoClosure = @Sendable (String) -> Void
    
    case logStashEcho(LogStashEchoClosure)
    case collection(
        routes: [MockSocketRoute]
    )
}
