import Foundation
import SwiftProtobuf

public enum WireError: Error { case size, invalidEnvelope }

public enum Envelope {
    static let protocolVersion: UInt32 = 2
    static let datagramSize = 1...1200

    public static func decode(_ data: Data) throws -> Snakes_V2_GameMessage {
        guard datagramSize.contains(data.count) else { throw WireError.size }
        let message = try Snakes_V2_GameMessage(serializedBytes: data)
        guard message.protocolVersion == protocolVersion, message.msgSeq >= 0, message.type != nil else {
            throw WireError.invalidEnvelope
        }
        return message
    }
    public static func encode(_ message: Snakes_V2_GameMessage) throws -> Data {
        guard message.protocolVersion == protocolVersion, message.msgSeq >= 0, message.type != nil else {
            throw WireError.invalidEnvelope
        }
        let bytes = try message.serializedData()
        guard bytes.count <= datagramSize.upperBound else { throw WireError.size }
        return bytes
    }
}
