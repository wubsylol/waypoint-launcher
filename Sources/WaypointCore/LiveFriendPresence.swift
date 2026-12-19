import Foundation

/// Only a transport drop is automatically retryable. A server-directed
/// disconnect or service refusal is an explicit end to the connection.
public enum LiveFriendsConnectionFailure: Error {
    case transportEnded
    case serverDisconnected(UInt64)
}

public enum BattleNetOwnStatus: String, CaseIterable, Sendable {
    case online = "Online"
    case away = "Away"
    case busy = "Busy"
    case appearOffline = "Appear Offline"
}

public enum BattleNetOwnStatusFailure: Error {
    case unavailable
    case refused(UInt64)
    case unconfirmed
}

/// Connection-scoped friend presence. Account IDs are used only for local conversation routing.
struct LiveFriendPresence {
    typealias W = BGSWire

    static let connectionService: UInt32 = 0x65446991
    static let friendsService = service("bnet.protocol.friends.v2.client.FriendsService")
    static let friendsListener = service("bnet.protocol.friends.v2.client.FriendsListener")
    static let presenceService = service("bnet.protocol.presence.PresenceService")
    static let presenceListener = service("bnet.protocol.presence.v1.PresenceListener")

    // Account presence operations follow OpenBNet's presence v1 update format.
    static func ownStatusBody(_ status: BattleNetOwnStatus, owner: UInt64, timestamp: UInt64) -> Data {
        func set(_ field: UInt64, _ value: Data) -> Data {
            let key = W.number(1, 0x424e) + W.number(2, 1) + W.number(3, field)
            return W.bytes(2, W.bytes(1, W.bytes(1, key) + W.bytes(2, value)) + W.number(2, 0))
        }
        var body = W.bytes(1, Entity.account(owner).encoded)
        body += set(7, W.number(2, status == .away ? 1 : 0))
        body += set(11, W.number(2, status == .busy ? 1 : 0))
        body += set(12, W.number(2, status == .appearOffline ? 1 : 0))
        if status == .away { body += set(8, W.number(3, timestamp)) }
        return body
    }

    struct Entity: Hashable {
        let high: UInt64
        let low: UInt64
        var kind: UInt64 { high >> 56 }
        static func account(_ id: UInt64) -> Self { Self(high: 1 << 56, low: id) }
        init(high: UInt64, low: UInt64) { self.high = high; self.low = low }
        init(_ data: Data) throws {
            let fields = try W.decode(data)
            self.init(high: try W.uint(fields, 1), low: try W.uint(fields, 2))
            guard low != 0 else { throw W.Failure.malformed }
        }
        var encoded: Data { W.fixed64(1, high) + W.fixed64(2, low) }
    }

    private struct Account {
        var receivedInitialState = false
        var onlineGames: [UInt64: Entity] = [:]
        var away = false
        var busy = false
    }

    private struct Game {
        var isOnline: Bool?
        var away: Bool?
        var title: UInt64?
    }

    private var roster: [UInt64: BattleNetFriend] = [:]
    private var accounts: [UInt64: Account] = [:]
    private var games: [Entity: Game] = [:]
    private(set) var subscribed: Set<Entity> = []

    mutating func setRoster(_ friends: [BattleNetFriend]) {
        roster = Dictionary(friends.compactMap { friend in
            UInt64(friend.id).map { ($0, friend) }
        }, uniquingKeysWith: { first, _ in first })
        accounts = accounts.filter { roster[$0.key] != nil }
        let activeGames = Set(accounts.values.flatMap { $0.onlineGames.values })
        games = games.filter { activeGames.contains($0.key) }
    }

    var desirableSubscriptions: Set<Entity> {
        Set(roster.keys.map(Entity.account)).union(accounts.values.flatMap { $0.onlineGames.values })
    }

    mutating func markSubscribed(_ entities: [Entity]) { subscribed.formUnion(entities) }
    mutating func markUnsubscribed(_ entities: [Entity]) {
        subscribed.subtract(entities)
        for entity in entities {
            if entity.kind == 1 { accounts[entity.low] = nil }
            else { games[entity] = nil }
        }
    }

    static func subscriptionBody(_ entities: [Entity], removing: Bool) -> Data {
        entities.reduce(into: W.number(removing ? 3 : 5, 1)) { $0 += W.bytes(2, $1.encoded) }
    }

    static func rejectedEntities(_ response: Data) throws -> Set<Entity> {
        try Set(messages(W.decode(response), 1).map { try Entity(W.data($0, 1)) })
    }

    mutating func apply(_ data: Data, initial: Bool) throws {
        for state in try Self.messages(W.decode(data), 2) {
            let entity = try Entity(W.data(state, 1))
            switch entity.kind {
            case 1 where entity == .account(entity.low) && roster[entity.low] != nil:
                var account = initial ? Account() : accounts[entity.low, default: Account()]
                if initial { account.receivedInitialState = true }
                for (field, slot, value) in try Self.operations(state, group: 1, fields: [3, 7, 11]) {
                    switch field {
                    case 3:
                        let game = try value.map { try Entity(W.data($0, 10)) }
                        guard game?.kind == 2 || game == nil else { throw W.Failure.malformed }
                        account.onlineGames[slot] = game
                    case 7: account.away = try Self.flag(value) ?? false
                    case 11: account.busy = try Self.flag(value) ?? false
                    default: break
                    }
                }
                accounts[entity.low] = account
            case 2 where subscribed.contains(entity):
                var game = initial ? Game() : games[entity, default: Game()]
                for (field, _, value) in try Self.operations(state, group: 2, fields: [1, 3, 10]) {
                    switch field {
                    case 1: game.isOnline = try Self.flag(value)
                    case 3:
                        let bytes = try value.map { try W.data($0, 8) }
                        game.title = bytes.flatMap { bytes in
                            guard (1...4).contains(bytes.count), bytes.allSatisfy({ (32...126).contains($0) }) else { return nil }
                            return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                        }
                    case 10: game.away = try Self.flag(value)
                    default: break
                    }
                }
                games[entity] = game
            default: continue
            }
        }
    }

    var rows: [FriendPresenceRow] {
        roster.map { id, friend in
            guard let account = accounts[id], account.receivedInitialState || !account.onlineGames.isEmpty else {
                return FriendPresenceRow(battleTag: friend.battleTag, status: "Status unavailable", games: [], activity: nil, accountID: id)
            }
            let online = Set(account.onlineGames.values).filter { games[$0]?.isOnline != false }
            let titles = Set(online.map {
                PresenceDiagnosticPage.gameName(games[$0]?.title ?? ($0.high & 0xffff_ffff))
            }).sorted()
            let status: String
            if online.isEmpty { status = "Offline" }
            else if account.busy { status = "Busy" }
            else if account.away || online.allSatisfy({ games[$0]?.away == true }) { status = "Away" }
            else { status = "Online" }
            return FriendPresenceRow(battleTag: friend.battleTag, status: status, games: titles, activity: nil, accountID: id)
        }.sorted(by: FriendPresenceRow.inGameFirst)
    }

    private static func messages(_ fields: W.Message, _ key: Int) throws -> [W.Message] {
        let entries = fields[key] ?? []
        guard entries.count <= 1000 else { throw W.Failure.oversized }
        return try entries.map {
            guard case .bytes(let raw) = $0 else { throw W.Failure.malformed }
            return try W.decode(raw)
        }
    }

    private static func operations(_ state: W.Message, group: UInt64, fields: Set<UInt64>) throws -> [(UInt64, UInt64, W.Message?)] {
        try messages(state, 2).compactMap { operation in
            let field = try W.decode(W.data(operation, 1))
            let key = try W.decode(W.data(field, 1))
            guard try W.uint(key, 1) == 0x424e, try W.uint(key, 2) == group else { return nil }
            let number = try W.uint(key, 3)
            guard fields.contains(number) else { return nil }
            let operationType = try W.uint(operation, 2, default: 0)
            guard operationType <= 1 else { return nil }
            let value = try operationType == 1 ? nil : W.decode(W.data(field, 2))
            return (number, try W.uint(key, 4, default: 0), value)
        }
    }

    private static func flag(_ value: W.Message?) throws -> Bool? {
        try value.map { try W.uint($0, 2) != 0 }
    }

    private static func service(_ name: String) -> UInt32 {
        name.utf8.reduce(2_166_136_261) { ($0 ^ UInt32($1)) &* 16_777_619 }
    }
}
