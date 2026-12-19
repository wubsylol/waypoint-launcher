import Foundation
import Network

/// Uses the saved game authorization, never website cookies or a second login.
/// A separate normal game-service session: do not run while a WoW client is open.
@MainActor
public final class NativeGameAccounts {
    public enum Failure: Error, LocalizedError {
        case unavailable, rejected(UInt64), owner, unsupported, gameRunning
        public var errorDescription: String? {
            switch self {
            case .unavailable: "Couldn’t retrieve your WoW accounts. Check your connection and try again."
            case .rejected: "Blizzard couldn’t authorize account discovery. Your saved account selection has been kept."
            case .owner: "Blizzard returned a different account identity. No account choices were changed."
            case .gameRunning: "Close World of Warcraft before retrieving accounts, then try again."
            case .unsupported: "Background account discovery is currently tested for Americas only."
            }
        }
    }
    private enum ReplyKind { case native, friends, sessionDiagnostic, applicationCredential, presenceQuery, sessionLifecycle, whisper }
    public private(set) var authenticatedProfile: NativeAccountProfile?
    private typealias W = BGSWire
    private var recordsDiagnostics = false
    private var inspectsApplicationHandle = false
    private var applicationHandleState: ApplicationHandleState = .missing
    private var applicationLogonRecord: W.Message?
    private var capturesApplicationHandle = false
    private var sessionLifecycle: ApplicationSessionLifecycle?
    private var inspectsAuthenticationContext = false
    private var usesAuthenticatedClientID = false
    private var authenticationReplyHasClientID = false
    private var logonNotificationHasClientID = false
    private var authenticationReplyClientID: Data?
    private var logonNotificationClientID: Data?
    private var includesConnectionIdentity = false
    private var connectionIdentity: String?
    private var diagnosticStage = SessionDiagnosticStage.connection
    private var diagnostics = NativeSessionDiagnostics(bindlessAccepted: nil, connectionIdentityPresent: false,
        logonRecordHasField3: false, logonRecordHasField2: false, logonRecordHasField5: false,
        sessionQueryStatus: 0, serverSessionIDPresent: nil)
    private let transport: any NativeAccountTransport
    private let timeout: Duration
    private var sequence: UInt64 = 1
    private var frames = 0
    private var lastFrameSent = ContinuousClock.now
    private var handleFriendsNotification: ((UInt32, UInt64, Data) throws -> Bool)?
    private var pendingOwnStatus: (token: UInt64, reply: AsyncThrowingStream<Void, any Error>.Continuation)?
    private var loggedIn = false
    private var expectedOwner: UInt64 = 0
    private var deadlineTask: Task<Void, Never>?
    private var closed = false

    public convenience init() { self.init(transport: TLSAccountTransport()) }
    init(transport: any NativeAccountTransport, timeout: Duration = .seconds(35)) {
        self.transport = transport; self.timeout = timeout
    }
    public func cancel() { closed = true; transport.cancel() }
    private func withAuthenticatedSession<T>(token: LoginToken, build: UInt64, region: Region, titleID: UInt64 = 0x576f57, platform: String = "Mc64", operation: () async throws -> T) async throws -> T {
        guard region == .us else { throw Failure.unsupported }
        guard let owner = UInt64(token.accountID), owner > 0, build > 0 else { throw Failure.owner }
        expectedOwner = owner
        deadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: self?.timeout ?? .seconds(35)) } catch { return }
            self?.cancel()
        }
        defer { deadlineTask?.cancel(); cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await transport.connect()
            try await send(service: 0, method: 1, token: 0, body: W.number(3, 1))
            let (header, connectionReply) = try await receive()
            guard try W.uint(header, 1) == 254, try W.uint(header, 3) == 0,
                  try W.uint(header, 6, default: 0) == 0 else { throw Failure.unavailable }
            if recordsDiagnostics {
                diagnosticStage = .connectionMetadata
                let connection = try W.decode(connectionReply)
                if let values = connection[7], values.count == 1,
                   case .number(let accepted) = values[0], accepted <= 1 {
                    diagnostics.bindlessAccepted = accepted == 1
                }
                diagnostics.connectionIdentityPresent = connection[9] != nil
                if includesConnectionIdentity {
                    let rawIdentity = try W.data(connection, 9)
                    guard rawIdentity.count <= 512,
                          let identity = String(data: rawIdentity, encoding: .utf8), !identity.isEmpty,
                          !identity.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                        throw SessionDiagnosticFailure.malformed(.connectionMetadata)
                    }
                    connectionIdentity = identity // In memory only; never displayed/logged.
                }
            }
            let request = W.number(1, titleID) + W.text(2, platform) + W.text(3, "enUS")
                + W.number(4, build) + W.bytes(10, W.text(1, token.value))
            if recordsDiagnostics { diagnosticStage = .authentication }
            _ = try await call(hash: 0xc02f8216, method: 1, body: request)
            while !loggedIn {
                let (header, body) = try await receive()
                try notification(header, body)
            }
            return try await operation()
        } onCancel: { [weak self] in Task { @MainActor in self?.cancel() } }
    }

    /// Experimental issuance-only control. "App" comes from a historical desktop
    /// client reference, not a claim of current entitlement. Discards the token:
    /// no target authentication, friends call, session API or persistent write.
    public func applicationCredentialPreflight(token: LoginToken, build: UInt64, region: Region) async throws {
        _ = try await issueApplicationCredential(token: token, build: build, region: region)
    }

    private func issueApplicationCredential(token: LoginToken, build: UInt64, region: Region) async throws -> LoginToken {
        try await withAuthenticatedSession(token: token, build: build, region: region) {
            let response = try await call(hash: 0xc02f8216, method: 3,
                body: W.number(1, 0x417070), replyKind: .applicationCredential)
            let data = try W.data(W.decode(response), 1)
            guard data.count <= 256, let text = String(data: data, encoding: .utf8),
                  let candidate = LoginToken(text) else { throw ApplicationCredentialFailure.format }
            guard candidate.accountID == String(expectedOwner) else { throw Failure.owner }
            return candidate
        }
    }

    /// Experimental second stage. Only authenticates as App, with a fresh
    /// same-owner credential held in memory. Neither connection creates an
    /// explicit application session or performs any social request.
    public func applicationAuthenticationPreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws {
        try await applicationAuthenticationPreflight(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts())
    }

    func applicationAuthenticationPreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64,
                                           region: Region, applicationClient: NativeGameAccounts) async throws {
        guard applicationBuild > 0 else { throw ApplicationAuthenticationFailure.unavailable }
        let candidate = try await issueApplicationCredential(token: token, build: build, region: region)
        try Task.checkCancellation()
        do {
            try await applicationClient.withAuthenticatedSession(token: candidate, build: applicationBuild, region: region,
                titleID: 0x417070, operation: {})
        } catch {
            // NWConnection cancellation may surface as a transport error.
            try Task.checkCancellation()
            switch error {
            case is CancellationError: throw CancellationError()
            case Failure.rejected(let code): throw ApplicationAuthenticationFailure.refused(code)
            case Failure.owner: throw ApplicationAuthenticationFailure.owner
            default: throw ApplicationAuthenticationFailure.unavailable
            }
        }
    }

    /// Controlled social read after fresh, owner-verified App authentication.
    /// No explicit session lifecycle, subscriptions, messages or persistent writes.
    public func applicationFriendsPreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws -> [BattleNetFriend] {
        try await applicationFriendsPreflight(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts())
    }

    func applicationFriendsPreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64,
                                     region: Region, applicationClient: NativeGameAccounts) async throws -> [BattleNetFriend] {
        guard applicationBuild > 0 else { throw ApplicationAuthenticationFailure.unavailable }
        let candidate = try await issueApplicationCredential(token: token, build: build, region: region)
        try Task.checkCancellation()
        do {
            return try await applicationClient.friends(token: candidate, build: applicationBuild, region: region,
                protocolVersion: .authenticatedContext, includeConnectionIdentity: false, titleID: 0x417070, fetchNames: true)
        } catch {
            try Task.checkCancellation()
            switch error {
            case is CancellationError: throw CancellationError()
            case let refusal as FriendSnapshotFailure: throw refusal
            case let context as AuthenticationContextFailure: throw context
            case Failure.rejected(let code): throw ApplicationAuthenticationFailure.refused(code)
            case Failure.owner: throw ApplicationAuthenticationFailure.owner
            default: throw ApplicationAuthenticationFailure.unavailable
            }
        }
    }

    /// Samples up to three IDs from this connection's freshly verified friends
    /// list, querying a fixed presence-key allowlist. No names/values are exposed.
    public func applicationPresencePreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws -> PresenceQuerySummary {
        try await applicationPresencePreflight(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts())
    }

    func applicationPresencePreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64,
                                      region: Region, applicationClient: NativeGameAccounts) async throws -> PresenceQuerySummary {
        guard applicationBuild > 0 else { throw ApplicationAuthenticationFailure.unavailable }
        let candidate = try await issueApplicationCredential(token: token, build: build, region: region)
        try Task.checkCancellation()
        applicationClient.recordsDiagnostics = true
        applicationClient.inspectsAuthenticationContext = true
        applicationClient.usesAuthenticatedClientID = true
        do {
            return try await applicationClient.withAuthenticatedSession(token: candidate, build: applicationBuild, region: region,
                titleID: 0x417070) {
                let friends = try await applicationClient.readFriends(protocolVersion: .authenticatedContext, fetchNames: false)
                var summary = PresenceQuerySummary()
                for friend in friends.prefix(3) {
                    try Task.checkCancellation()
                    guard let id = UInt64(friend.id), id > 0 else { throw PresenceQueryFailure.identity }
                    let reply = try await applicationClient.call(hash: 0x138d200c, method: 5,
                        body: PresenceDiagnosticPage.request(friendID: id), replyKind: .presenceQuery)
                    let page = try PresenceDiagnosticPage.decode(reply, expectedFriend: id)
                    summary.sampledFriends += 1
                    summary.states += page.states
                    summary.fieldKinds.formUnion(page.fieldKinds)
                    summary.gameTitles.formUnion(page.gameTitles)
                }
                return summary
            }
        } catch {
            try Task.checkCancellation()
            switch error {
            case is CancellationError: throw CancellationError()
            case let presence as PresenceQueryFailure: throw presence
            case let friends as FriendSnapshotFailure: throw friends
            case let context as AuthenticationContextFailure: throw context
            case Failure.rejected(let code): throw ApplicationAuthenticationFailure.refused(code)
            case Failure.owner: throw ApplicationAuthenticationFailure.owner
            default: throw ApplicationAuthenticationFailure.unavailable
            }
        }
    }

    /// Existing-session query under App authentication, not session creation.
    public func applicationSessionPreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws -> NativeSessionDiagnostics {
        try await applicationSessionPreflight(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts())
    }

    func applicationSessionPreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64,
                                    region: Region, applicationClient: NativeGameAccounts) async throws -> NativeSessionDiagnostics {
        guard applicationBuild > 0 else { throw ApplicationAuthenticationFailure.unavailable }
        let candidate = try await issueApplicationCredential(token: token, build: build, region: region)
        try Task.checkCancellation()
        do {
            return try await applicationClient.sessionDiagnostics(token: candidate, build: applicationBuild, region: region,
                includeConnectionIdentity: false, useAuthenticatedClientID: true, titleID: 0x417070)
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// Auth-only metadata control; no session/friends/presence call follows login.
    public func applicationHandlePreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws -> ApplicationHandleDiagnostics {
        try await applicationHandlePreflight(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts())
    }

    func applicationHandlePreflight(token: LoginToken, build: UInt64, applicationBuild: UInt64,
                                     region: Region, applicationClient: NativeGameAccounts) async throws -> ApplicationHandleDiagnostics {
        guard applicationBuild > 0 else { throw ApplicationAuthenticationFailure.unavailable }
        let candidate = try await issueApplicationCredential(token: token, build: build, region: region)
        try Task.checkCancellation()
        applicationClient.inspectsAuthenticationContext = true
        applicationClient.inspectsApplicationHandle = true
        do {
            return try await applicationClient.withAuthenticatedSession(token: candidate, build: applicationBuild, region: region,
                titleID: 0x417070) {
                ApplicationHandleDiagnostics(state: applicationClient.applicationHandleState,
                    authenticatedContextPresent: applicationClient.logonNotificationClientID != nil)
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// Consequential opt-in experiment. Never called by the launcher/probes that
    /// only read data. Requires explicit live-test approval and closed clients.
    public func applicationSessionLifecycleTest(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws -> ApplicationSessionTestReport {
        try await applicationSessionLifecycleTest(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts())
    }

    /// Read-only presence sample inside a consequential temporary App session.
    public func applicationSessionPresenceTest(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws -> ApplicationSessionTestReport {
        try await applicationSessionLifecycleTest(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts(), samplePresence: true)
    }

    /// Local opt-in viewer; rows are returned only after verified destruction.
    public func applicationFriendsPresenceViewer(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region) async throws -> ApplicationSessionTestReport {
        try await applicationSessionLifecycleTest(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts(), samplePresence: true, fetchPresenceNames: true)
    }

    func applicationSessionLifecycleTest(token: LoginToken, build: UInt64, applicationBuild: UInt64,
                                        region: Region, applicationClient: NativeGameAccounts, samplePresence: Bool = false, fetchPresenceNames: Bool = false) async throws -> ApplicationSessionTestReport {
        guard applicationBuild > 0 else { throw ApplicationSessionTestFailure.unavailable }
        let candidate = try await issueApplicationCredential(token: token, build: build, region: region)
        try Task.checkCancellation()
        applicationClient.inspectsAuthenticationContext = true
        applicationClient.usesAuthenticatedClientID = true
        applicationClient.inspectsApplicationHandle = true
        applicationClient.capturesApplicationHandle = true
        return try await applicationClient.withAuthenticatedSession(token: candidate, build: applicationBuild, region: region,
            titleID: 0x417070) {
            guard let record = applicationClient.applicationLogonRecord,
                  let context = applicationClient.logonNotificationClientID else { throw ApplicationSessionTestFailure.unavailable }
            let lifecycle = try ApplicationSessionLifecycle(owner: applicationClient.expectedOwner, record: record, context: context)
            var rows: [FriendPresenceRow] = []
            var presenceComplete = false
            var presenceSummary: PresenceQuerySummary?
            var presenceStatus = "Not requested"
            applicationClient.sessionLifecycle = lifecycle
            defer { applicationClient.sessionLifecycle = nil; applicationClient.applicationLogonRecord = nil; applicationClient.capturesApplicationHandle = false }
            do {
                try Task.checkCancellation()
                lifecycle.markSubmitted()
                let response = try await applicationClient.call(hash: 0x7b37d770, method: 1,
                    body: lifecycle.request, replyKind: .sessionLifecycle)
                try lifecycle.acceptCreationResponse(response)
                while !lifecycle.confirmed {
                    let (header, body) = try await applicationClient.receive()
                    try applicationClient.notification(header, body)
                }
                if samplePresence {
                    presenceStatus = "Friends lookup did not complete"
                    let friends = try await applicationClient.readFriends(protocolVersion: .authenticatedContext, fetchNames: fetchPresenceNames)
                    var summary = PresenceQuerySummary()
                    presenceStatus = "Presence query did not complete"
                    let samplingDeadline = ContinuousClock.now.advanced(by: .seconds(20))
                    for friend in friends.prefix(fetchPresenceNames ? 64 : 3) {
                        if ContinuousClock.now >= samplingDeadline { break }
                        try Task.checkCancellation()
                        guard lifecycle.confirmed, !lifecycle.report.destructionCallbackVerified,
                              let id = UInt64(friend.id), id > 0 else { throw ApplicationSessionTestFailure.identity }
                        do {
                            let reply = try await applicationClient.call(hash: 0x138d200c, method: 5,
                                body: PresenceDiagnosticPage.desktopAccountRequest(friendID: id), replyKind: .presenceQuery)
                            let page = try PresenceDiagnosticPage.decode(reply, expectedFriend: id)
                            summary.sampledFriends += 1; summary.states += page.states
                            if fetchPresenceNames {
                                rows.append(FriendPresenceRow(battleTag: friend.battleTag, status: page.availabilityLabel,
                                    games: page.onlineGameTitles.sorted(), activity: page.onlineGameHandles > 0 ? page.activity : nil))
                            }
                            summary.fieldKinds.formUnion(page.fieldKinds); summary.gameTitles.formUnion(page.gameTitles)
                            summary.onlineGameHandles += page.onlineGameHandles
                            for (label, count) in page.selectedStatusCounts { summary.selectedStatusCounts[label, default: 0] += count }
                        } catch PresenceQueryFailure.refused(let code) {
                            presenceStatus = "Presence query refused (\(code))"
                            throw PresenceQueryFailure.refused(code)
                        }
                    }
                    presenceComplete = summary.sampledFriends == friends.count
                    presenceSummary = summary
                    presenceStatus = friends.isEmpty ? "Friends list empty; no presence query sent" : "Presence sample succeeded"
                }
                guard !lifecycle.report.destructionCallbackVerified else { throw ApplicationSessionTestFailure.unavailable }
                try lifecycle.markDestroySubmitted()
                _ = try await applicationClient.call(hash: 0x7b37d770, method: 3, replyKind: .sessionLifecycle)
                try lifecycle.acceptDestroyResponse()
                try await applicationClient.observeSessionDestruction(lifecycle)
            } catch {
                lifecycle.recordFailure(error)
                // Cleanup only a validated creation in this same still-open context.
                // Cancellation/deadline/identity conflicts never trigger a new connection.
                if lifecycle.canDestroy && !applicationClient.closed && !Task.isCancelled {
                    do {
                        try lifecycle.markDestroySubmitted()
                        _ = try await applicationClient.call(hash: 0x7b37d770, method: 3, replyKind: .sessionLifecycle)
                        try lifecycle.acceptDestroyResponse()
                        try await applicationClient.observeSessionDestruction(lifecycle)
                    } catch { lifecycle.recordFailure(error) }
                }
            }
            var report = lifecycle.report
            if lifecycle.report.destroyRequestAccepted && lifecycle.report.destructionCallbackVerified,
               presenceSummary != nil, !Task.isCancelled {
                report.friendPresenceRows = rows; report.presenceComplete = presenceComplete
            }
            report.presenceSummary = presenceSummary; report.presenceStatus = presenceStatus
            return report
        }
    }

    /// Passive observation only: no retry, reconnect, or additional RPC.
    private func observeSessionDestruction(_ lifecycle: ApplicationSessionLifecycle) async throws {
        guard !lifecycle.report.destructionCallbackVerified else { return }
        let observationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.cancel()
        }
        defer { observationDeadline.cancel() }
        while !lifecycle.report.destructionCallbackVerified {
            try Task.checkCancellation()
            let (header, body) = try await receive()
            try notification(header, body)
        }
    }

    /// A single conversation operation. The desktop session is verified before
    /// use and destroyed on the same connection. An ambiguous send is never retried.
    public func applicationWhisper(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region,
                                   peer: UInt64, text: String?, stillRequested: @MainActor () -> Bool) async throws -> FriendWhisperResult {
        try await applicationWhisper(token: token, build: build, applicationBuild: applicationBuild, region: region,
            peer: peer, text: text, client: NativeGameAccounts(), stillRequested: stillRequested)
    }

    func applicationWhisper(token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region,
                            peer: UInt64, text: String?, client: NativeGameAccounts,
                            stillRequested: @MainActor () -> Bool) async throws -> FriendWhisperResult {
        guard peer > 0, peer != UInt64(token.accountID), stillRequested() else { throw FriendWhisperFailure.unavailable }
        let request = try text.map { try FriendWhispers.send(peer: peer, text: $0) } ?? FriendWhispers.history(peer: peer)
        let credential = try await issueApplicationCredential(token: token, build: build, region: region)
        guard stillRequested() else { throw FriendWhisperFailure.unavailable }
        client.inspectsAuthenticationContext = true
        client.usesAuthenticatedClientID = true
        client.inspectsApplicationHandle = true
        client.capturesApplicationHandle = true
        return try await client.withAuthenticatedSession(token: credential, build: applicationBuild, region: region,
                                                         titleID: 0x417070) {
            guard stillRequested(), let record = client.applicationLogonRecord,
                  let context = client.logonNotificationClientID else { throw FriendWhisperFailure.unavailable }
            let lifecycle = try ApplicationSessionLifecycle(owner: client.expectedOwner, record: record, context: context)
            client.sessionLifecycle = lifecycle
            defer { client.sessionLifecycle = nil; client.applicationLogonRecord = nil }
            var result = FriendWhisperResult()
            var sendSubmitted = false
            do {
                lifecycle.markSubmitted()
                let response = try await client.call(hash: 0x7b37d770, method: 1,
                    body: lifecycle.request, replyKind: .sessionLifecycle)
                try lifecycle.acceptCreationResponse(response)
                while !lifecycle.confirmed {
                    let (header, body) = try await client.receive()
                    try client.notification(header, body)
                }
                let roster = try await client.readFriends(protocolVersion: .authenticatedContext, fetchNames: false)
                guard roster.contains(where: { UInt64($0.id) == peer }), stillRequested() else {
                    throw FriendWhisperFailure.unavailable
                }
                _ = try await client.call(hash: FriendWhispers.service, method: 1, replyKind: .whisper)
                guard stillRequested(), lifecycle.confirmed, !lifecycle.report.destructionCallbackVerified else {
                    throw FriendWhisperFailure.unavailable
                }
                sendSubmitted = text != nil
                let reply = try await client.call(hash: FriendWhispers.service, method: text == nil ? 3 : 4,
                    body: request, replyKind: .whisper)
                do {
                    result.messages = try FriendWhispers.decode(reply, owner: client.expectedOwner, peer: peer, sent: sendSubmitted)
                } catch {
                    throw sendSubmitted ? FriendWhisperFailure.sendUnconfirmed : .unavailable
                }
            } catch {
                if let failure = error as? FriendWhisperFailure { result.failure = failure }
                else if case ApplicationSessionTestFailure.refused(let code) = error { result.failure = .refused(code) }
                else { result.failure = sendSubmitted ? .sendUnconfirmed : .unavailable }
                lifecycle.recordFailure(error)
            }
            if lifecycle.canDestroy, !client.closed, !Task.isCancelled {
                do {
                    try lifecycle.markDestroySubmitted()
                    _ = try await client.call(hash: 0x7b37d770, method: 3, replyKind: .sessionLifecycle)
                    try lifecycle.acceptDestroyResponse()
                    try await client.observeSessionDestruction(lifecycle)
                } catch { lifecycle.recordFailure(error) }
            }
            let report = lifecycle.report
            result.cleanupUnconfirmed = (report.creationResponseVerified || report.outcome.contains("cleanup unconfirmed"))
                && !(report.destroyRequestAccepted && report.destructionCallbackVerified)
            if result.cleanupUnconfirmed, text == nil { result.messages = [] }
            return result
        }
    }

    /// Retrieves only the verified identity; no licence/social/session RPCs.
    public func fetchProfile(token: LoginToken, build: UInt64, region: Region) async throws -> NativeAccountProfile {
        try await withAuthenticatedSession(token: token, build: build, region: region) {
            guard let profile = authenticatedProfile else { throw Failure.unavailable }
            return profile
        }
    }

    /// Owner-verified v2 GenerateAuthToken request for supported cross-game sign-in.
    /// Schema/method verified against installed Forever static descriptors.
    public enum CredentialTarget: Sendable {
        case worldOfWarcraft, diabloIV, hearthstone
        var titleID: UInt64 {
            switch self { case .worldOfWarcraft: 0x576f57; case .diabloIV: 0x46656e; case .hearthstone: 0x57544347 }
        }
        public var displayName: String {
            switch self { case .worldOfWarcraft: "World of Warcraft"; case .diabloIV: "Diablo IV"; case .hearthstone: "Hearthstone" }
        }
        public var codename: String {
            switch self { case .worldOfWarcraft: "WoW"; case .diabloIV: "Fen"; case .hearthstone: "WTCG" }
        }
        public var productCode: String {
            switch self { case .worldOfWarcraft: "wowf"; case .diabloIV: "fenris"; case .hearthstone: "hsb" }
        }
        var platform: String { self == .diabloIV ? "Wn64" : "Mc64" }
        /// Only these cross-game routes have been enabled and validated.
        public init?(sharedCodename: String) {
            switch sharedCodename { case "Fen": self = .diabloIV; case "WTCG": self = .hearthstone; default: return nil }
        }
    }
    public func requestCredential(token: LoginToken, build: UInt64, region: Region,
                                  target: CredentialTarget = .diabloIV) async throws -> LoginToken {
        try await withAuthenticatedSession(token: token, build: build, region: region) {
            let response = try await call(hash: 0xc02f8216, method: 3, body: W.number(1, target.titleID))
            let data = try W.data(W.decode(response), 1)
            guard data.count <= 256, let text = String(data: data, encoding: .utf8),
                  let issued = LoginToken(text), issued.accountID == String(expectedOwner) else { throw Failure.owner }
            return issued
        }
    }

    /// Isolated target-service acceptance check; no game licence/session selection.
    public func validateCredential(token: LoginToken, build: UInt64, region: Region, target: CredentialTarget) async throws {
        try await withAuthenticatedSession(token: token, build: build, region: region,
                                           titleID: target.titleID, platform: target.platform) {
            guard authenticatedProfile?.accountID == token.accountID else { throw Failure.owner }
        }
    }

    public func discover(token: LoginToken, build: UInt64, region: Region) async throws -> [GameAccount] {
        try await withAuthenticatedSession(token: token, build: build, region: region) {
            let owner = expectedOwner
            let body = try await call(hash: 0x22dc2464, method: 108)
            let links = try W.decode(W.data(W.decode(body), 1))[1] ?? []
            guard links.count <= 100 else { throw Failure.unavailable }
            var seen = Set<String>(), handles: [(UInt64, Data)] = []
            for link in links {
                guard case .bytes(let handle) = link else { throw Failure.unavailable }
                let fields = try W.decode(handle)
                let id = try W.uint(fields, 1), title = try W.uint(fields, 2), regionID = try W.uint(fields, 3)
                guard id > 0, title <= UInt32.max, regionID <= UInt32.max,
                      seen.insert("\(id):\(title):\(regionID)").inserted else { throw Failure.unavailable }
                if title == 5_730_135, regionID == 1 { handles.append((id, handle)) }
            }
            guard handles.count <= 20 else { throw Failure.unavailable }
            var accounts: [GameAccount] = []
            for (id, handle) in handles {
                let response = try await call(hash: 0x22dc2464, method: 201, body: W.bytes(1, handle))
                let info = try W.decode(W.data(W.decode(response), 1))
                guard try W.uint(info, 1) == owner else { throw Failure.owner }
                guard let name = String(data: try W.data(info, 2), encoding: .utf8),
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw Failure.unavailable }
                accounts.append(GameAccount(titleID: "5730135", accountID: String(id), name: name, region: region.rawValue))
            }
            return accounts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    /// Follow the roster and presence on one authenticated connection. The
    /// caller cancels its task to close the connection and its subscriptions.
    public func watchApplicationFriends(
        token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region,
        onStatusPublisher: @MainActor ((@MainActor (BattleNetOwnStatus) async throws -> Void)?) -> Void = { _ in },
        onUpdate: @escaping @MainActor ([FriendPresenceRow]) -> Void
    ) async throws {
        try await watchApplicationFriends(token: token, build: build, applicationBuild: applicationBuild,
            region: region, applicationClient: NativeGameAccounts(),
            onStatusPublisher: onStatusPublisher, onUpdate: onUpdate)
    }

    func watchApplicationFriends(
        token: LoginToken, build: UInt64, applicationBuild: UInt64, region: Region,
        applicationClient client: NativeGameAccounts,
        onStatusPublisher: @MainActor ((@MainActor (BattleNetOwnStatus) async throws -> Void)?) -> Void,
        onUpdate: @escaping @MainActor ([FriendPresenceRow]) -> Void
    ) async throws {
        var stage = "authorization"
        do {
            let credential = try await issueApplicationCredential(token: token, build: build, region: region)
            try Task.checkCancellation()
            client.inspectsAuthenticationContext = true
            client.usesAuthenticatedClientID = true
            stage = "connection"
            try await client.withAuthenticatedSession(token: credential, build: applicationBuild, region: region,
                                                       titleID: 0x417070) {
                stage = "subscription"
                onStatusPublisher { [weak client] status in
                    guard let client else { throw BattleNetOwnStatusFailure.unavailable }
                    try await client.publishOwnStatus(status)
                }
                defer { onStatusPublisher(nil) }
                try await client.followFriends(onUpdate: onUpdate)
            }
        } catch {
            try Task.checkCancellation()
            var fields: [String: Any] = ["stage": stage]
            switch error {
            case FriendSnapshotFailure.requestRejected(let code), PresenceQueryFailure.refused(let code),
                 ApplicationCredentialFailure.refused(let code), Failure.rejected(let code):
                fields["reason"] = "refused"
                fields["status"] = code
            case Failure.owner, PresenceQueryFailure.identity, AuthenticationContextFailure.missingClientID:
                fields["reason"] = "identity"
            case LiveFriendsConnectionFailure.serverDisconnected(let code):
                fields["reason"] = "server_disconnected"
                fields["status"] = code
            case is BGSWire.Failure:
                fields["reason"] = "invalid_frame"
            default:
                fields["reason"] = "connection_ended"
            }
            Log.notice(.auth, "friends_feed_failed", nil, fields)
            throw error
        }
    }

    func followFriends(keepAliveInterval: Duration = .seconds(60),
                       onUpdate: @MainActor ([FriendPresenceRow]) -> Void) async throws {
        var presence = LiveFriendPresence()
        var rejected = Set<LiveFriendPresence.Entity>()
        var reloadRoster = true
        var rowsChanged = true
        var lastRows: [FriendPresenceRow]?
        var sawUsablePresence = false
        var friendCallbacks = 0
        var presenceCallbacks = 0

        handleFriendsNotification = { service, method, body in
            switch service {
            case LiveFriendPresence.friendsListener:
                friendCallbacks += 1
                if method == 1 || method == 2 { reloadRoster = true }
                return true
            case LiveFriendPresence.presenceListener:
                presenceCallbacks += 1
                if method == 1 || method == 2 {
                    try presence.apply(body, initial: method == 1)
                    rowsChanged = true
                }
                return true
            default: return false
            }
        }
        defer {
            finishOwnStatus(.failure(BattleNetOwnStatusFailure.unconfirmed))
            handleFriendsNotification = nil
            Log.info(.auth, "friends_feed_ended", nil, [
                "ready": sawUsablePresence, "friend_callbacks": friendCallbacks,
                "presence_callbacks": presenceCallbacks, "refused_subscriptions": rejected.count,
                "cancelled": Task.isCancelled,
            ])
        }
        let keepAlive = Task { [weak self] in
            do {
                while let deadline = self?.lastFrameSent.advanced(by: keepAliveInterval) {
                    try await ContinuousClock().sleep(until: deadline)
                    guard let self, !self.closed else { return }
                    guard ContinuousClock.now >= self.lastFrameSent.advanced(by: keepAliveInterval) else { continue }
                    let token = self.sequence
                    self.sequence += 1
                    try await self.send(service: 0, method: 5, token: token, body: Data(),
                                        hash: LiveFriendPresence.connectionService)
                    Log.debug(.auth, "friends_feed_keepalive")
                }
            } catch {
                if !Task.isCancelled { self?.cancel() }
            }
        }
        defer { keepAlive.cancel() }
        _ = try await call(hash: LiveFriendPresence.friendsService, method: 1, replyKind: .friends)

        // Bootstrap already has an authentication deadline. Once live, bound
        // requests individually without treating a quiet friends list as an error.
        func withRequestDeadline<T>(_ operation: () async throws -> T) async throws -> T {
            if deadlineTask != nil { return try await operation() }
            let expiry = Task { [weak self] in
                do { try await Task.sleep(for: self?.timeout ?? .seconds(35)) } catch { return }
                self?.cancel()
            }
            defer { expiry.cancel() }
            return try await operation()
        }

        func syncSubscriptions() async throws {
            let desired = presence.desirableSubscriptions
            guard desired.count <= 4096 else { throw W.Failure.oversized }
            rejected.formIntersection(desired)
            let removed = Array(presence.subscribed.subtracting(desired))
            let added = Array(desired.subtracting(presence.subscribed).subtracting(rejected))
            for (removing, entities) in [(true, removed), (false, added)] {
                for offset in stride(from: 0, to: entities.count, by: 100) {
                    try Task.checkCancellation()
                    let batch = Array(entities[offset..<min(offset + 100, entities.count)])
                    // A presence callback may arrive before the subscription reply.
                    if !removing { presence.markSubscribed(batch) }
                    let response = try await withRequestDeadline {
                        try await call(hash: LiveFriendPresence.presenceService, method: removing ? 9 : 8,
                            body: LiveFriendPresence.subscriptionBody(batch, removing: removing), replyKind: .presenceQuery)
                    }
                    if removing {
                        presence.markUnsubscribed(batch)
                    } else {
                        let refused = try LiveFriendPresence.rejectedEntities(response).intersection(batch)
                        rejected.formUnion(refused)
                        presence.markUnsubscribed(Array(refused))
                    }
                }
            }
        }

        while true {
            try Task.checkCancellation()
            if reloadRoster {
                reloadRoster = false
                let roster = try await withRequestDeadline {
                    try await readFriends(protocolVersion: .authenticatedContext, fetchNames: true)
                }
                presence.setRoster(roster)
                rowsChanged = true
            }
            try await syncSubscriptions()
            let desired = presence.desirableSubscriptions
            if reloadRoster || desired.subtracting(rejected) != presence.subscribed { continue }
            if rowsChanged {
                rowsChanged = false
                try Task.checkCancellation()
                let rows = presence.rows
                if !sawUsablePresence, rows.isEmpty || rows.contains(where: { $0.status != "Status unavailable" }) {
                    sawUsablePresence = true
                    deadlineTask?.cancel()
                    deadlineTask = nil
                    Log.info(.auth, "friends_feed_ready", nil, ["presence_callbacks": presenceCallbacks])
                }
                if sawUsablePresence, rows != lastRows {
                    lastRows = rows
                    onUpdate(rows)
                }
            }
            let (header, body) = try await receive()
            try notification(header, body)
        }
    }

    private func publishOwnStatus(_ status: BattleNetOwnStatus) async throws {
        try Task.checkCancellation()
        guard loggedIn, !closed, handleFriendsNotification != nil, pendingOwnStatus == nil,
              let profile = authenticatedProfile, profile.accountID == String(expectedOwner),
              let rawIdentity = logonNotificationClientID,
              let identity = String(data: rawIdentity, encoding: .utf8),
              !identity.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BattleNetOwnStatusFailure.unavailable
        }
        let token = sequence
        sequence += 1
        let timestamp = UInt64(max(0, Date().timeIntervalSince1970) * 1_000_000)
        let body = LiveFriendPresence.ownStatusBody(status, owner: expectedOwner, timestamp: timestamp)
        let timeoutTask = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            guard pendingOwnStatus?.token == token else { return }
            finishOwnStatus(.failure(BattleNetOwnStatusFailure.unconfirmed))
            cancel()
        }
        defer { timeoutTask.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let (replies, reply) = AsyncThrowingStream<Void, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
            pendingOwnStatus = (token, reply)
            defer {
                if pendingOwnStatus?.token == token {
                    finishOwnStatus(.failure(BattleNetOwnStatusFailure.unconfirmed))
                    cancel()
                }
            }
            try await send(service: 0, method: 3, token: token, body: body,
                           hash: LiveFriendPresence.presenceService, clientID: identity)
            var responses = replies.makeAsyncIterator()
            guard try await responses.next() != nil else { throw BattleNetOwnStatusFailure.unconfirmed }
        } onCancel: {
            Task { @MainActor in
                guard self.pendingOwnStatus?.token == token else { return }
                self.finishOwnStatus(.failure(CancellationError()))
                self.cancel()
            }
        }
    }

    private func finishOwnStatus(_ result: Result<Void, any Error>) {
        let reply = pendingOwnStatus?.reply
        pendingOwnStatus = nil
        switch result {
        case .success:
            reply?.yield(())
            reply?.finish()
        case .failure(let error): reply?.finish(throwing: error)
        }
    }

    /// Experimental friends read using the selected protocol. The explicit
    /// subscription mode closes after its initial snapshot. Does not set presence,
    /// mutate friendships, send messages, or persist returned friend data.
    public func friends(token: LoginToken, build: UInt64, region: Region, protocolVersion: FriendSnapshotProtocol = .current, includeConnectionIdentity: Bool = false) async throws -> [BattleNetFriend] {
        try await friends(token: token, build: build, region: region, protocolVersion: protocolVersion,
            includeConnectionIdentity: includeConnectionIdentity, titleID: 0x576f57)
    }

    private func friends(token: LoginToken, build: UInt64, region: Region, protocolVersion: FriendSnapshotProtocol,
                         includeConnectionIdentity: Bool, titleID: UInt64, fetchNames: Bool = false) async throws -> [BattleNetFriend] {
        if protocolVersion == .authenticatedContext {
            guard !includeConnectionIdentity else { throw Failure.unsupported }
            recordsDiagnostics = true
            inspectsAuthenticationContext = true
            usesAuthenticatedClientID = true
        }
        if includeConnectionIdentity { recordsDiagnostics = true; includesConnectionIdentity = true }
        return try await withAuthenticatedSession(token: token, build: build, region: region, titleID: titleID) {
            try await readFriends(protocolVersion: protocolVersion, fetchNames: fetchNames)
        }
    }

    private func readFriends(protocolVersion: FriendSnapshotProtocol, fetchNames: Bool) async throws -> [BattleNetFriend] {
        if recordsDiagnostics { diagnosticStage = .friendsQuery }
        if protocolVersion == .legacySubscription {
            // Connection-scoped listener object 1. The initial subscription
            // response contains the list in field 5; close immediately after
            // parsing it. Never keep a social subscription in the launcher.
            let response = try await call(hash: 0xa3ddb1bd, method: 1, body: W.number(2, 1), replyKind: .friends)
            return try LegacyFriendSnapshot.decode(response, friendsField: 5)
        }
        if protocolVersion == .legacy {
            let response = try await call(hash: 0xa3ddb1bd, method: 13, replyKind: .friends)
            return try LegacyFriendSnapshot.decode(response)
        }
        var result: [BattleNetFriend] = [], seenIDs = Set<String>(), continuations = Set<UInt64>()
        var continuation: UInt64 = 0
        for _ in 0..<20 {
            // GetFriendsOptions.fetch_names is false/omitted in the ID-only control.
            var request = fetchNames ? W.bytes(1, W.number(1, 1)) : Data()
            if continuation != 0 { request += W.number(2, continuation) }
            // Explicit control: only the method's client-call bit changes.
            let method: UInt64 = protocolVersion == .currentClientCall ? 0x40000005 : 5
            let response = try await call(hash: 0x5869be8c, method: method, body: request, replyKind: .friends)
            let page = try FriendSnapshotPage.decode(response)
            for friend in page.friends {
                guard seenIDs.insert(friend.id).inserted, result.count < 1000 else { throw Failure.unavailable }
                result.append(friend)
            }
            guard let next = page.continuation, next != 0 else {
                return result.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            }
            guard continuations.insert(next).inserted else { throw Failure.unavailable }
            continuation = next
        }
        throw Failure.unavailable
    }

    /// Read-only connection metadata plus GetSessionState. Sends no session
    /// creation, restoration, destruction or mark-alive request.
    public func sessionDiagnostics(token: LoginToken, build: UInt64, region: Region, includeConnectionIdentity: Bool = false, useAuthenticatedClientID: Bool = false) async throws -> NativeSessionDiagnostics {
        try await sessionDiagnostics(token: token, build: build, region: region,
            includeConnectionIdentity: includeConnectionIdentity, useAuthenticatedClientID: useAuthenticatedClientID,
            titleID: 0x576f57)
    }

    private func sessionDiagnostics(token: LoginToken, build: UInt64, region: Region,
                                    includeConnectionIdentity: Bool, useAuthenticatedClientID: Bool,
                                    titleID: UInt64) async throws -> NativeSessionDiagnostics {
        guard !(includeConnectionIdentity && useAuthenticatedClientID) else { throw Failure.unsupported }
        recordsDiagnostics = true
        includesConnectionIdentity = includeConnectionIdentity
        if useAuthenticatedClientID { inspectsAuthenticationContext = true; usesAuthenticatedClientID = true }
        do {
            return try await withAuthenticatedSession(token: token, build: build, region: region, titleID: titleID) {
                do {
                    diagnosticStage = .query
                    let reply = try await call(hash: 0x7b37d770, method: 5, replyKind: .sessionDiagnostic)
                    diagnosticStage = .response
                    let response = try W.decode(reply)
                    diagnostics.serverSessionIDPresent = false
                    if response[1] != nil {
                        let state = try W.decode(W.data(response, 1))
                        if state[1] != nil {
                            let identity = try W.decode(W.data(state, 1))
                            guard try W.uint(identity, 1) == expectedOwner else { throw Failure.owner }
                            diagnostics.serverSessionIDPresent = true
                        }
                    }
                    diagnostics.sessionQueryStatus = 0
                } catch SessionDiagnosticRefusal.response(let code) {
                    diagnostics.sessionQueryStatus = code
                    diagnostics.serverSessionIDPresent = nil
                }
                return diagnostics
            }
        } catch is W.Failure { throw SessionDiagnosticFailure.malformed(diagnosticStage) }
        catch Failure.unavailable { throw SessionDiagnosticFailure.unavailable(diagnosticStage) }
    }

    /// Connect/authenticate only, then close. No friends, session-query or
    /// session-creation RPC is sent. Actual header IDs stay inside this instance.
    public func authenticationContextDiagnostics(token: LoginToken, build: UInt64, region: Region) async throws -> AuthenticationContextDiagnostics {
        recordsDiagnostics = true
        inspectsAuthenticationContext = true
        return try await withAuthenticatedSession(token: token, build: build, region: region) {
            let match: Bool?
            if let reply = authenticationReplyClientID, let logon = logonNotificationClientID { match = reply == logon }
            else { match = nil }
            return AuthenticationContextDiagnostics(connectionIdentityPresent: diagnostics.connectionIdentityPresent,
                authenticationReplyClientIDPresent: authenticationReplyHasClientID,
                logonNotificationClientIDPresent: logonNotificationHasClientID, replyAndLogonIDsMatch: match)
        }
    }

    private func boundedHeaderClientID(_ header: W.Message) -> Data? {
        guard let values = header[13], values.count == 1, case .bytes(let data) = values[0],
              !data.isEmpty, data.count <= 512 else { return nil }
        return data
    }

    private func send(service: UInt64, method: UInt64, token: UInt64, body: Data, hash: UInt32? = nil, clientID: String? = nil) async throws {
        try Task.checkCancellation()
        guard !closed, body.count <= 1_048_576 else { throw Failure.unavailable }
        var header = W.number(1, service) + W.number(2, method) + W.number(3, token) + W.number(5, UInt64(body.count))
        if let hash { header += W.fixed32(11, hash) }
        if let clientID { header += W.text(13, clientID) }
        try await sendFrame(header: header, body: body)
    }

    private func sendFrame(header: Data, body: Data) async throws {
        try Task.checkCancellation()
        guard !closed else { throw Failure.unavailable }
        let frame = Data([UInt8(header.count >> 8), UInt8(header.count & 255)]) + header + body
        lastFrameSent = .now
        do {
            try await transport.send(frame)
        } catch {
            try Task.checkCancellation()
            if handleFriendsNotification != nil { throw LiveFriendsConnectionFailure.transportEnded }
            throw error
        }
    }

    private func exact(_ count: Int) async throws -> Data {
        guard count >= 0, count <= 1_048_576 else { throw Failure.unavailable }
        var result = Data()
        while result.count < count {
            try Task.checkCancellation()
            guard !closed else {
                if handleFriendsNotification != nil { throw LiveFriendsConnectionFailure.transportEnded }
                throw Failure.unavailable
            }
            let chunk: Data
            do {
                chunk = try await transport.read(maximum: count - result.count)
            } catch {
                try Task.checkCancellation()
                if handleFriendsNotification != nil { throw LiveFriendsConnectionFailure.transportEnded }
                throw error
            }
            guard !chunk.isEmpty, chunk.count <= count - result.count else { throw Failure.unavailable }
            result += chunk
        }
        return result
    }

    private func receive() async throws -> (W.Message, Data) {
        while true {
            if handleFriendsNotification == nil {
                frames += 1
                guard frames <= 100 else { throw Failure.unavailable }
            }
            let prefix = [UInt8](try await exact(2)), length = Int(prefix[0]) * 256 + Int(prefix[1])
            guard length > 0, length <= 8192 else { throw Failure.unavailable }
            let header = try W.decode(await exact(length))
            for field in [1, 2, 3, 5, 6, 9, 11] where header[field] != nil { _ = try W.uint(header, field) }
            let size = try W.uint(header, 5, default: 0)
            guard size <= 1_048_576 else { throw Failure.unavailable }
            let body = try await exact(Int(size))
            if let pendingOwnStatus, try W.uint(header, 1) == 254, try W.uint(header, 3) == pendingOwnStatus.token {
                if header[13] != nil, boundedHeaderClientID(header) != logonNotificationClientID { throw Failure.owner }
                let status = try W.uint(header, 6, default: 0)
                finishOwnStatus(status == 0 ? .success(()) : .failure(BattleNetOwnStatusFailure.refused(status)))
                continue
            }
            if handleFriendsNotification != nil, try await handleFriendsConnectionFrame(header, body: body) { continue }
            return (header, body)
        }
    }

    private func handleFriendsConnectionFrame(_ header: W.Message, body: Data) async throws -> Bool {
        guard try W.uint(header, 1) == 0,
              try W.uint(header, 11, default: 0) == UInt64(LiveFriendPresence.connectionService) else { return false }
        let method = try W.uint(header, 2) & 0x3fff_ffff
        switch method {
        case 3:
            // Reply only to the server's echo on this established connection.
            let request = try W.decode(body)
            var reply = Data()
            if request[1] != nil { reply += W.fixed64(1, try W.uint(request, 1)) }
            if request[3] != nil { reply += W.bytes(2, try W.data(request, 3)) }
            let token = try W.uint(header, 3)
            try await sendFrame(header: W.number(1, 254) + W.number(3, token) + W.number(5, UInt64(reply.count)), body: reply)
            Log.debug(.auth, "friends_feed_echo_answered")
            return true
        case 4:
            let reason = try W.uint(W.decode(body), 1, default: 0)
            throw LiveFriendsConnectionFailure.serverDisconnected(reason)
        default: return false
        }
    }

    private func call(hash: UInt32, method: UInt64, body: Data = Data(), replyKind: ReplyKind = .native) async throws -> Data {
        let token = sequence; sequence += 1
        if replyKind == .sessionLifecycle {
            guard let lifecycle = sessionLifecycle else { throw ApplicationSessionTestFailure.identity }
            try lifecycle.validateContext(logonNotificationClientID)
        }
        var clientID: String?
        if (replyKind == .friends || replyKind == .sessionDiagnostic || replyKind == .presenceQuery || replyKind == .sessionLifecycle || replyKind == .whisper), usesAuthenticatedClientID {
            guard loggedIn, let rawIdentity = logonNotificationClientID,
                  let identity = String(data: rawIdentity, encoding: .utf8),
                  !identity.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw AuthenticationContextFailure.missingClientID
            }
            clientID = identity
        } else if (replyKind == .sessionDiagnostic || replyKind == .friends), includesConnectionIdentity {
            guard let identity = connectionIdentity else { throw SessionDiagnosticFailure.unavailable(diagnosticStage) }
            clientID = identity
            diagnostics.connectionIdentityIncluded = true
        }
        try await send(service: 0, method: method, token: token, body: body, hash: hash, clientID: clientID)
        while true {
            let (header, response) = try await receive()
            if try W.uint(header, 1) == 254 {
                guard try W.uint(header, 3) == token else { throw Failure.unavailable }
                if (replyKind == .friends || replyKind == .sessionDiagnostic || replyKind == .presenceQuery || replyKind == .sessionLifecycle || replyKind == .whisper), usesAuthenticatedClientID, header[13] != nil {
                    guard boundedHeaderClientID(header) == logonNotificationClientID else { throw Failure.owner }
                }
                let status = try W.uint(header, 6, default: 0)
                guard status == 0 else {
                    switch replyKind {
                    case .friends: throw FriendSnapshotFailure.requestRejected(status)
                    case .sessionDiagnostic: throw SessionDiagnosticRefusal.response(status)
                    case .native: throw Failure.rejected(status)
                    case .applicationCredential: throw ApplicationCredentialFailure.refused(status)
                    case .presenceQuery: throw PresenceQueryFailure.refused(status)
                    case .sessionLifecycle: throw ApplicationSessionTestFailure.refused(status)
                    case .whisper: throw FriendWhisperFailure.refused(status)
                    }
                }
                if inspectsAuthenticationContext, hash == 0xc02f8216, method == 1 {
                    authenticationReplyHasClientID = header[13] != nil
                    authenticationReplyClientID = boundedHeaderClientID(header)
                }
                return response
            }
            try notification(header, response)
        }
    }
    private func notification(_ header: W.Message, _ body: Data) throws {
        let hash = try W.uint(header, 11), method = try W.uint(header, 2) & 0x3fff_ffff
        // This first chat implementation reads the requested conversation on
        // demand. Ignore transient listener events during its short session.
        if hash == UInt64(FriendWhispers.listener), sessionLifecycle?.confirmed == true { return }
        if hash == 0xbca72135, let lifecycle = sessionLifecycle {
            let context = header[13] == nil ? nil : boundedHeaderClientID(header)
            guard header[13] == nil || context != nil else { throw ApplicationSessionTestFailure.identity }
            try lifecycle.notification(method: method, headerContext: context, data: body)
            return
        }
        if let handleFriendsNotification, let service = UInt32(exactly: hash),
           service == LiveFriendPresence.friendsListener || service == LiveFriendPresence.presenceListener {
            if usesAuthenticatedClientID, header[13] != nil {
                guard let actual = boundedHeaderClientID(header), actual == logonNotificationClientID else { throw Failure.owner }
            }
            if try handleFriendsNotification(service, method, body) { return }
        }
        guard hash == 0x9da8116b || hash == 0xecb8b826 else {
            // A long-lived Friends connection can receive other social
            // notifications. Only the two subscribed listeners affect it.
            if loggedIn, handleFriendsNotification != nil { return }
            if recordsDiagnostics { throw SessionDiagnosticFailure.unexpectedCallback(diagnosticStage, service: hash, method: method) }
            throw Failure.unavailable
        }
        switch method {
        case 1:
            if hash == 0x9da8116b, sessionLifecycle != nil { throw ApplicationSessionTestFailure.identity }
            let message = try W.decode(body), status = try W.uint(message, 1, default: 0)
            guard status == 0 else { throw Failure.rejected(status) }
            let record = try W.decode(W.data(message, 2))
            guard try W.uint(record, 1) == expectedOwner else { throw Failure.owner }
            if inspectsApplicationHandle {
                applicationHandleState = ApplicationHandleMetadata.classify(record)
                if capturesApplicationHandle && applicationHandleState == .matching {
                    applicationLogonRecord = [2: record[2] ?? []]
                }
            }
            if recordsDiagnostics {
                // Desktop schema names are only hypotheses for this game reply.
                // Observe optional metadata instead of enforcing its wire type.
                diagnostics.logonRecordHasField3 = record[3] != nil
                diagnostics.logonRecordHasField2 = record[2] != nil
                diagnostics.logonRecordHasField5 = record[5] != nil
                diagnostics.logonRecordShape = record.keys.sorted().prefix(64).map { field in
                    let categories = Set((record[field] ?? []).map { value in
                        switch value { case .number: "numeric"; case .bytes: "length-delimited" }
                    }).sorted().joined(separator: "/")
                    return "field \(field): \(categories)"
                }
            }
            if inspectsAuthenticationContext {
                logonNotificationHasClientID = header[13] != nil
                logonNotificationClientID = boundedHeaderClientID(header)
            }
            authenticatedProfile = NativeAccountProfile(accountID: String(expectedOwner), record: record)
            loggedIn = true
        case 2:
            let state = try W.decode(W.data(W.decode(body), 1))
            for field in state.keys { _ = try W.uint(state, field) }
        case 3: guard body.isEmpty else { throw Failure.unavailable }
        default:
            if recordsDiagnostics { throw SessionDiagnosticFailure.unexpectedCallback(diagnosticStage, service: hash, method: method) }
            throw Failure.unavailable // Never answer an external challenge.
        }
        // These listener methods are NO_RESPONSE: do not send RPC acknowledgements.
    }
}

/// Internal seam for deterministic disconnect/cancellation tests. Production
/// always creates TLSAccountTransport with normal system trust validation.
@MainActor
protocol NativeAccountTransport: AnyObject {
    func connect() async throws
    func send(_ data: Data) async throws
    func read(maximum: Int) async throws -> Data
    func cancel()
}

@MainActor
private final class TLSAccountTransport: NativeAccountTransport {
    private let connection = NWConnection(host: "us.actual.battle.net", port: 1119, using: .tls)
    private var ready: CheckedContinuation<Void, Error>?
    private var closed = false
    func cancel() {
        closed = true; connection.cancel()
        ready?.resume(throwing: CancellationError()); ready = nil
    }
    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            guard !closed else { continuation.resume(throwing: CancellationError()); return }
            ready = continuation
            connection.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, let pending = self.ready else { return }
                    switch state {
                    case .ready: self.ready = nil; pending.resume()
                    case .failed, .cancelled: self.ready = nil; pending.resume(throwing: NativeGameAccounts.Failure.unavailable)
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
        }
    }

    func send(_ data: Data) async throws {
        guard !closed else { throw CancellationError() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if error != nil { continuation.resume(throwing: NativeGameAccounts.Failure.unavailable) }
                else { continuation.resume() }
            })
        }
    }
    func read(maximum: Int) async throws -> Data {
        guard !closed else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, error in
                guard error == nil, let data, !data.isEmpty else {
                    continuation.resume(throwing: NativeGameAccounts.Failure.unavailable); return
                }
                continuation.resume(returning: data)
            }
        }
    }
}

/// Only the issuance RPC uses this error; auth failures keep their own stage.
public enum ApplicationCredentialFailure: Error {
    case refused(UInt64), format
}

public enum ApplicationAuthenticationFailure: Error {
    case refused(UInt64), owner, unavailable
}
