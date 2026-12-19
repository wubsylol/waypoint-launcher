import Foundation

public struct FriendWhisper: Equatable, Sendable {
    let timestamp: UInt64
    let position: UInt64
    public let text: String
    public let sentByMe: Bool
}

public enum FriendWhisperFailure: Error {
    case unavailable, invalidMessage, refused(UInt64), sendUnconfirmed
}

public struct FriendWhisperResult: Sendable {
    public var messages: [FriendWhisper] = []
    public var failure: FriendWhisperFailure?
    public var cleanupUnconfirmed = false
}

// Wire format documented by OpenBNet's WhisperService v2 implementation.
enum FriendWhispers {
    typealias Wire = BGSWire
    static let service: UInt32 = hash("bnet.protocol.whisper.v2.client.WhisperService")
    static let listener: UInt32 = hash("bnet.protocol.whisper.v2.client.WhisperListener")
    private static func hash(_ name: String) -> UInt32 {
        name.utf8.reduce(2_166_136_261) { ($0 ^ UInt32($1)) &* 16_777_619 }
    }

    static func history(peer: UInt64) -> Data {
        Wire.number(1, peer) + Wire.bytes(2, Wire.number(3, 50))
    }

    static func send(peer: UInt64, text: String) throws -> Data {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 255 else {
            throw FriendWhisperFailure.invalidMessage
        }
        return Wire.number(1, peer) + Wire.bytes(2, Wire.text(1, text))
    }

    static func decode(_ response: Data, owner: UInt64, peer: UInt64, sent: Bool) throws -> [FriendWhisper] {
        let fields = try Wire.decode(response)
        let messages = fields[1] ?? []
        guard messages.count <= 500, !sent || messages.count == 1 else { throw Wire.Failure.malformed }
        return try messages.map { value in
            guard case .bytes(let raw) = value else { throw Wire.Failure.malformed }
            let fields = try Wire.decode(raw)
            let sender = try Wire.uint(fields, 2)
            let recipient = try Wire.uint(fields, 3)
            guard (sender == owner && recipient == peer) || (!sent && sender == peer && recipient == owner) else {
                throw Wire.Failure.malformed
            }
            let id = try Wire.decode(Wire.data(fields, 1))
            let text = try Wire.data(fields, 5)
            guard text.count <= 4096, let string = String(data: text, encoding: .utf8) else { throw Wire.Failure.malformed }
            return FriendWhisper(timestamp: try Wire.uint(id, 1), position: try Wire.uint(id, 2, default: 0),
                                 text: string, sentByMe: sender == owner)
        }.sorted { ($0.timestamp, $0.position) < ($1.timestamp, $1.position) }
    }
}
