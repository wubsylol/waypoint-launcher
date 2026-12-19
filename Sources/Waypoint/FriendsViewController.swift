import AppKit
import WaypointCore

/// Window-scoped friends subscription with a manual snapshot fallback.
@MainActor
final class FriendsViewController: NSViewController, NSSearchFieldDelegate {
    #if DEBUG
    private let isDemo = ProcessInfo.processInfo.arguments.contains("--friends-demo")
    #else
    private let isDemo = false
    #endif
    private let model: AppModel
    private var owner: String?
    private var rows: [FriendPresenceRow] = []
    private var task: Task<Void, Never>?
    private var liveTask: Task<Void, Never>?
    private var liveGeneration = UUID()
    private var isFriendsOpen = false
    private var reconnectAfterStop = false
    private var isLive = false
    private var lastRefresh: Date?
    private var showsOffline = false
    private let account = NSTextField.label(.body)
    private let statusMenu = NSPopUpButton(frame: .zero, pullsDown: true)
    private var publishStatus: (@MainActor (BattleNetOwnStatus) async throws -> Void)?
    private var lastAcceptedStatus: BattleNetOwnStatus?
    private var statusTask: Task<Void, Never>?
    private var statusFeedback: String?
    private let summary = NSTextField.label(.caption1, color: .secondaryLabelColor)
    private let separator = NSBox()
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let search = NSSearchField()
    private let refresh = NSButton()
    private let reconnect = NSButton(title: "Reconnect", target: nil, action: nil)
    private let spinner = NSProgressIndicator.spinner()
    private let list = FriendsListStack()
    private let offline = NSButton()
    private var snapshotComplete = false
    private var friendsPanel: NSStackView?
    private let chat = FriendsChatView(frame: .zero)
    private var conversation: (id: UInt64, tag: String)?
    private var chatMessages: [FriendWhisper] = []
    private var chatTask: Task<Void, Never>?
    private var chatGeneration = UUID()

    init(model: AppModel) { self.model = model; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        spinner.isDisplayedWhenStopped = false
        account.font = .systemFont(ofSize: 14, weight: .semibold)
        account.lineBreakMode = .byTruncatingTail
        account.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusMenu.menu?.autoenablesItems = false
        statusMenu.addItem(withTitle: "Status")
        for status in BattleNetOwnStatus.allCases {
            let item = NSMenuItem(title: status.rawValue, action: #selector(changeOwnStatus(_:)), keyEquivalent: "")
            item.target = self
            statusMenu.menu?.addItem(item)
        }
        statusMenu.setAccessibilityLabel("My Battle.net status")
        statusMenu.isEnabled = false
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh friends")
        refresh.bezelStyle = .texturedRounded; refresh.imagePosition = .imageOnly
        refresh.target = self; refresh.action = #selector(refreshFriends)
        refresh.toolTip = "Load a friends snapshot. Close Blizzard games and Battle.net on all devices first."
        refresh.setAccessibilityLabel("Load Friends Snapshot")
        reconnect.target = self
        reconnect.action = #selector(reconnectFriends)
        reconnect.isHidden = true
        let heading = NSStackView(views: [account, statusMenu, NSView(), spinner, reconnect, refresh])
        heading.spacing = 8
        heading.alignment = .centerY
        search.placeholderString = "Search friends"; search.delegate = self
        notice.font = .systemFont(ofSize: 12); notice.textColor = .secondaryLabelColor
        notice.maximumNumberOfLines = 0
        offline.font = .systemFont(ofSize: 11, weight: .semibold)
        offline.contentTintColor = .secondaryLabelColor
        offline.isBordered = false
        offline.alignment = .left
        offline.target = self
        offline.action = #selector(toggleOffline)
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 3
        list.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView(); scroll.documentView = list
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        separator.boxType = .separator
        let root = NSStackView(views: [heading, search, notice, scroll, separator, summary])
        root.orientation = .vertical; root.alignment = .leading; root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 16, left: 14, bottom: 12, right: 14)
        for child in [heading, search, notice, scroll, separator, summary] as [NSView] {
            child.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28).isActive = true
        }
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        friendsPanel = root
        chat.isHidden = true
        chat.back.target = self; chat.back.action = #selector(backToFriends)
        chat.refresh.target = self; chat.refresh.action = #selector(loadChat)
        chat.send.target = self; chat.send.action = #selector(sendChat)
        let panels = NSStackView(views: [root, chat])
        panels.orientation = .vertical
        panels.alignment = .leading
        root.widthAnchor.constraint(equalTo: panels.widthAnchor).isActive = true
        chat.widthAnchor.constraint(equalTo: panels.widthAnchor).isActive = true
        view = panels
        observeChanges { [weak self] in
            guard let self else { return }
            self.accountChanged()
            if !self.model.running.isEmpty { self.stopLive() }
            self.updateRefreshButton()
            self.render()
        }
        if isDemo {
            account.stringValue = "Waypoint Demo#1000"
            rows = [
                FriendPresenceRow(battleTag: "Jaina#1201", status: "Online", games: ["Battle.net app", "Battle.net mobile app", "World of Warcraft"], activity: "Exploring Azeroth"),
                FriendPresenceRow(battleTag: "Lorath#1202", status: "Busy", games: ["Diablo IV"], activity: "Sanctuary"),
                FriendPresenceRow(battleTag: "Chromie#1203", status: "Away", games: ["Battle.net app"], activity: nil),
                FriendPresenceRow(battleTag: "Anduin#1204", status: "Online", games: ["Hearthstone"], activity: "In a match"),
                FriendPresenceRow(battleTag: "Alexstrasza#1206", status: "Online", games: ["Battle.net mobile app"], activity: nil),
                FriendPresenceRow(battleTag: "Thrall#1205", status: "Offline", games: [], activity: nil),
            ]
            lastRefresh = Date(); snapshotComplete = true
            notice.stringValue = "Sample data · No connection made"; refresh.isEnabled = false
        }
        render()
    }

    private func updateRefreshButton() {
        let available = !isDemo && model.activeAccount != nil && task == nil && liveTask == nil && chatTask == nil
            && !model.isSigningIn && !model.experimentalFriendsCleanupUnconfirmed
        refresh.isEnabled = available
        reconnect.isHidden = !isFriendsOpen || !available
    }

    @objc private func reconnectFriends() {
        guard isFriendsOpen, liveTask == nil else { return }
        isFriendsOpen = false
        refreshWhenOpened()
    }

    @objc private func changeOwnStatus(_ sender: NSMenuItem) {
        guard let status = BattleNetOwnStatus(rawValue: sender.title),
              isLive, publishStatus != nil, statusTask == nil else { return }
        let generation = liveGeneration
        statusFeedback = "Updating your status…"
        statusTask = Task {
            guard isFriendsOpen, generation == liveGeneration,
                  let publishStatus, !Task.isCancelled else {
                if generation == liveGeneration {
                    statusTask = nil
                    statusFeedback = nil
                    render()
                }
                return
            }
            let feedback: String?
            do {
                try await publishStatus(status)
                guard generation == liveGeneration else { return }
                if self.publishStatus != nil { lastAcceptedStatus = status }
                feedback = nil
            } catch BattleNetOwnStatusFailure.refused(let code) {
                feedback = "Battle.net declined the status change (\(code))."
            } catch BattleNetOwnStatusFailure.unavailable {
                feedback = "Status changes require an active Friends connection."
            } catch {
                feedback = "Battle.net didn’t confirm the status change."
            }
            guard generation == liveGeneration else { return }
            statusTask = nil
            statusFeedback = feedback
            render()
        }
        render()
    }

    private func accountChanged() {
        guard !isDemo else { return }
        let active = model.activeAccount
        account.stringValue = active?.displayName ?? "Not signed in"
        account.toolTip = active?.displayName
        guard owner != active?.id else { return }
        resetChat()
        stopLive()
        task?.cancel(); rows = []; lastRefresh = nil; snapshotComplete = false
        owner = active?.id; notice.stringValue = ""; search.stringValue = ""
        if isFriendsOpen, owner != nil, !model.isSigningIn, model.running.isEmpty {
            isFriendsOpen = false
            refreshWhenOpened()
        }
    }

    func refreshWhenOpened() {
        _ = view
        let alreadyOpen = isFriendsOpen
        isFriendsOpen = true
        guard !alreadyOpen, !isDemo, task == nil, chatTask == nil, conversation == nil, let accountID = model.activeAccount?.id,
              !model.isSigningIn, !model.isPreparingToQuit, !model.experimentalFriendsCleanupUnconfirmed else { return }
        if liveTask != nil {
            reconnectAfterStop = true
            return
        }
        let generation = UUID()
        liveGeneration = generation
        notice.stringValue = "Connecting to friends…"
        notice.isHidden = false
        spinner.startAnimation(nil)
        liveTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.liveTask = nil
                self.spinner.stopAnimation(nil)
                self.updateRefreshButton()
                self.render()
                // A close followed by a quick reopen can race transport shutdown.
                if self.isFriendsOpen, self.reconnectAfterStop {
                    self.reconnectAfterStop = false
                    self.isFriendsOpen = false
                    self.refreshWhenOpened()
                }
            }
            do {
                try await self.model.watchExperimentalFriends(accountID: accountID, onReconnect: {
                    guard self.isFriendsOpen, generation == self.liveGeneration,
                          self.model.activeAccount?.id == accountID, !Task.isCancelled else { return }
                    self.markLiveUnavailable()
                    self.notice.stringValue = "Connection dropped. Reconnecting…"
                    self.spinner.startAnimation(nil)
                    self.render()
                }, onStatusPublisher: { publish in
                    guard generation == self.liveGeneration else { return }
                    self.publishStatus = publish
                    if publish == nil { self.lastAcceptedStatus = nil }
                    self.render()
                }) { rows in
                    guard self.isFriendsOpen, generation == self.liveGeneration,
                          self.model.activeAccount?.id == accountID, !Task.isCancelled else { return }
                    self.isLive = true
                    self.rows = rows
                    self.snapshotComplete = !rows.contains { $0.status == "Status unavailable" }
                    self.lastRefresh = Date()
                    self.notice.stringValue = ""
                    self.spinner.stopAnimation(nil)
                    self.render()
                }
            } catch {
                guard generation == self.liveGeneration else { return }
                let wasLive = self.isLive
                self.markLiveUnavailable()
                self.notice.stringValue = Self.liveFailureMessage(error, receivedData: wasLive)
            }
        }
        updateRefreshButton()
    }

    private static func liveFailureMessage(_ error: Error, receivedData: Bool) -> String {
        switch error {
        case let failure as FriendsPanelFailure: failure.message
        case FriendSnapshotFailure.requestRejected(let code), PresenceQueryFailure.refused(let code):
            "Battle.net declined the live subscription (\(code)). You can load a snapshot."
        case LiveFriendsConnectionFailure.transportEnded:
            "The live connection ended. Reconnect to update these statuses."
        case LiveFriendsConnectionFailure.serverDisconnected(let code):
            "Battle.net closed the live connection (\(code)). You can reconnect or load a snapshot."
        case NativeGameAccounts.Failure.owner:
            "The live connection returned a different account. Reconnect to try again."
        case is BGSWire.Failure:
            "The live connection returned an unexpected response. You can load a snapshot."
        default:
            receivedData ? "Live updates stopped. Reconnect to update these statuses."
                : "No live status arrived. Reconnect or load a snapshot."
        }
    }

    func stopWatching() {
        isFriendsOpen = false
        resetChat()
        stopLive()
    }

    @objc private func openChat(_ sender: FriendChatButton) {
        guard let target = sender.row, let id = target.accountID, let tag = target.battleTag,
              isFriendsOpen, chatTask == nil, task == nil, statusTask == nil,
              !model.experimentalFriendsCleanupUnconfirmed else { return }
        stopLive()
        conversation = (id, tag)
        chat.title.stringValue = tag
        friendsPanel?.isHidden = true
        chat.isHidden = false
        loadChat()
    }

    @objc private func backToFriends() {
        resetChat()
        if chatTask == nil, isFriendsOpen {
            isFriendsOpen = false
            refreshWhenOpened()
        }
    }

    private func resetChat() {
        guard conversation != nil else { return }
        chatGeneration = UUID()
        conversation = nil
        chatMessages = []
        chat.composer.stringValue = ""
        chat.show([], peer: "")
        chat.isHidden = true
        friendsPanel?.isHidden = false
    }

    @objc private func loadChat() { runChat(text: nil) }
    @objc private func sendChat() {
        guard chat.send.isEnabled else { return }
        runChat(text: chat.composer.stringValue)
    }

    private func runChat(text: String?) {
        guard let conversation, let owner, chatTask == nil, !model.experimentalFriendsCleanupUnconfirmed else { return }
        let generation = chatGeneration
        chat.setState(busy: true, available: true, feedback: text == nil ? "Loading recent messages…" : "Sending…")
        chatTask = Task {
            defer {
                chatTask = nil
                updateRefreshButton()
                if self.conversation == nil, model.experimentalFriendsCleanupUnconfirmed {
                    notice.stringValue = "Battle.net did not confirm that the chat session closed."
                }
                render()
                if self.conversation == nil, isFriendsOpen {
                    isFriendsOpen = false
                    refreshWhenOpened()
                }
            }
            await liveTask?.value
            guard generation == chatGeneration, isFriendsOpen else { return }
            do {
                let result = try await model.experimentalFriendWhisper(accountID: owner, peer: conversation.id, text: text) {
                    self.chatGeneration == generation && self.isFriendsOpen
                }
                guard generation == chatGeneration else { return }
                var feedback = ""
                if let failure = result.failure {
                    feedback = switch failure {
                    case .invalidMessage: "Enter a message of up to 255 bytes."
                    case .refused(let code): "Battle.net declined the request (\(code))."
                    case .sendUnconfirmed: "Delivery is uncertain. Refresh before sending again."
                    case .unavailable: "Battle.net messaging is unavailable."
                    }
                    if case .sendUnconfirmed = failure { chat.composer.stringValue = "" }
                } else if text == nil, !result.cleanupUnconfirmed {
                    chatMessages = result.messages
                    if chatMessages.isEmpty { feedback = "No recent messages." }
                } else if text != nil {
                    chatMessages += result.messages.filter { !chatMessages.contains($0) }
                    chat.composer.stringValue = ""
                }
                if result.cleanupUnconfirmed {
                    feedback += (feedback.isEmpty ? "" : "\n") + "Battle.net did not confirm that the chat session closed."
                }
                chat.show(chatMessages, peer: conversation.tag)
                chat.setState(busy: false, available: !result.cleanupUnconfirmed, feedback: feedback)
            } catch {
                guard generation == chatGeneration else { return }
                let feedback = (error as? FriendsPanelFailure)?.message ?? "Couldn’t connect to Battle.net messaging."
                chat.setState(busy: false, available: !model.experimentalFriendsCleanupUnconfirmed, feedback: feedback)
            }
        }
    }

    private func stopLive() {
        reconnectAfterStop = false
        liveGeneration = UUID()
        liveTask?.cancel()
        publishStatus = nil
        lastAcceptedStatus = nil
        statusTask?.cancel()
        statusTask = nil
        statusFeedback = nil
        markLiveUnavailable()
        notice.stringValue = ""
    }

    private func markLiveUnavailable() {
        isLive = false
        // Keep the last confirmed values with their original timestamp.
        // A connection failure gives us no new information about any friend.
    }

    @objc private func refreshFriends() {
        guard !isDemo, liveTask == nil, task == nil, chatTask == nil, conversation == nil,
              let active = model.activeAccount else { return }
        owner = active.id
        refresh.isEnabled = false; spinner.startAnimation(nil)
        // Retain existing rows as an explicitly dated snapshot during refresh.
        notice.stringValue = "Refreshing… Close Blizzard games on all devices."
        notice.isHidden = false
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.task = nil; self.spinner.stopAnimation(nil)
                self.updateRefreshButton()
                self.render()
            }
            do {
                let report = try await self.model.experimentalFriendsSnapshot(accountID: active.id)
                if self.model.experimentalFriendsCleanupUnconfirmed {
                    self.notice.stringValue = "Connection closed, but session cleanup could not be confirmed. Stop testing and report this result."
                    self.render(); return
                }
                guard self.owner == active.id, self.model.activeAccount?.id == active.id, !Task.isCancelled else { return }
                guard report.destroyRequestAccepted && report.destructionCallbackVerified else {
                    self.notice.stringValue = "Friends unavailable. \(report.outcome). Your saved login is unchanged."
                    self.render(); return
                }
                guard report.presenceSummary != nil else {
                    self.notice.stringValue = "Friends could not be refreshed. \(report.presenceStatus). Your saved login is unchanged."
                    self.render(); return
                }
                self.rows = report.friendPresenceRows; self.snapshotComplete = report.presenceComplete
                self.lastRefresh = Date(); self.notice.stringValue = ""
                self.render()
            } catch is CancellationError {
                if self.owner == active.id { self.notice.stringValue = "Refresh stopped. The previous snapshot has been kept." }
            } catch {
                if self.owner == active.id { self.notice.stringValue = (error as? FriendsPanelFailure)?.message ?? "Couldn’t connect to friends. Your saved login is unchanged." }
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) { render() }
    @objc private func toggleOffline() { showsOffline.toggle(); render() }

    private func render() {
        statusMenu.isEnabled = isLive && publishStatus != nil && statusTask == nil
        statusMenu.itemArray.first?.title = lastAcceptedStatus?.rawValue ?? "Status"
        for item in statusMenu.itemArray.dropFirst() {
            item.state = item.title == lastAcceptedStatus?.rawValue ? .on : .off
        }
        for child in list.arrangedSubviews { list.removeArrangedSubview(child); child.removeFromSuperview() }
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = rows.filter { row in
            query.isEmpty || ([row.battleTag ?? "", row.status] + row.games + [row.activity ?? ""])
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }.sorted(by: FriendPresenceRow.inGameFirst)
        let unknown = filtered.filter { $0.status == "Status unavailable" }
        let online = filtered.filter { $0.status != "Offline" && $0.status != "Status unavailable" }
        let offlineRows = filtered.filter { $0.status == "Offline" }
        let coverage = snapshotComplete ? "" : " · Partial list"
        if isLive {
            summary.stringValue = "Live\(coverage)"
        } else if let lastRefresh {
            let time = lastRefresh.formatted(date: .omitted, time: .shortened)
            summary.stringValue = "Last updated at \(time)\(coverage)"
        } else { summary.stringValue = "" }
        if let statusFeedback { summary.stringValue = statusFeedback }
        summary.isHidden = summary.stringValue.isEmpty
        separator.isHidden = summary.isHidden
        if rows.isEmpty {
            if model.activeAccount == nil {
                addEmpty("Sign in to see your friends", detail: "Choose a Battle.net account in the Waypoint library.")
            } else if lastRefresh != nil {
                addEmpty("No friends returned", detail: "Try refreshing again later.")
            }
        } else if filtered.isEmpty { addEmpty("No matching friends", detail: "Try a different name or game.") }
        else {
            if !online.isEmpty {
                addSection("Online", count: online.count)
                for row in online { addRow(row) }
            }
            if !unknown.isEmpty {
                addSection("Status Unavailable", count: unknown.count)
                for row in unknown { addRow(row) }
            }
            if !offlineRows.isEmpty {
                if query.isEmpty {
                    offline.title = "\(showsOffline ? "▾" : "▸")  Offline  \(offlineRows.count)"
                    offline.setAccessibilityLabel("\(showsOffline ? "Hide" : "Show") \(offlineRows.count) offline friends")
                    add(offline)
                } else { addSection("Offline", count: offlineRows.count) }
                if showsOffline || !query.isEmpty { for row in offlineRows { addRow(row) } }
            }
        }
        notice.isHidden = notice.stringValue.isEmpty
    }
    private func add(_ child: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false; list.addArrangedSubview(child)
        child.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
    }
    private func addSection(_ title: String, count: Int) {
        let label = NSTextField(labelWithString: "\(title)  \(count)")
        label.font = .systemFont(ofSize: 11, weight: .semibold); label.textColor = .secondaryLabelColor
        add(label)
    }
    private func addEmpty(_ title: String, detail: String) {
        let icon = NSImageView(image: NSImage(systemSymbolName: "person.2", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .tertiaryLabelColor
        let heading = NSTextField(wrappingLabelWithString: title); heading.font = .systemFont(ofSize: 14, weight: .semibold)
        let text = NSTextField(wrappingLabelWithString: detail); text.textColor = .secondaryLabelColor; text.font = .systemFont(ofSize: 12)
        let stack = NSStackView(views: [icon, heading, text]); stack.orientation = .vertical; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 30, left: 8, bottom: 12, right: 8)
        for label in [heading, text] { label.alignment = .center; label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true }
        add(stack)
    }
    private func addRow(_ row: FriendPresenceRow) {
        let color: NSColor = switch row.status { case "Offline": .tertiaryLabelColor; case "Away": .systemOrange; case "Busy": .systemRed; case "Status unavailable", "Online (status unavailable)": .secondaryLabelColor; default: .systemGreen }
        let avatar = FriendsMonogram(name: row.battleTag ?? "?", color: color)
        avatar.widthAnchor.constraint(equalToConstant: 34).isActive = true; avatar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        avatar.setAccessibilityElement(true); avatar.setAccessibilityRole(.image)
        avatar.setAccessibilityLabel(row.status); avatar.toolTip = row.status
        let name = NSTextField.label(.body); name.stringValue = row.battleTag ?? "BattleTag unavailable"
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        let text = NSStackView(views: [name]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 3
        name.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        if !row.visibleTitles.isEmpty {
            let detail = NSTextField.label(.caption1, color: .secondaryLabelColor)
            detail.stringValue = row.visibleTitles.joined(separator: " · ")
            detail.toolTip = detail.stringValue
            text.addArrangedSubview(detail); detail.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        }
        if row.isInGame, let activity = row.activity, !activity.isEmpty {
            let label = NSTextField.label(.caption1, color: .secondaryLabelColor); label.stringValue = activity
            text.addArrangedSubview(label); label.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        }
        let stack = NSStackView(views: [avatar, text]); stack.spacing = 10; stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)
        let canChat = row.accountID != nil && row.battleTag != nil
        if canChat {
            let button = FriendChatButton()
            button.row = row
            button.image = NSImage(systemSymbolName: "bubble.left", accessibilityDescription: "Message")
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.target = self; button.action = #selector(openChat(_:))
            button.setAccessibilityLabel("Message \(row.battleTag ?? "")")
            button.toolTip = "Message"
            button.isEnabled = task == nil && chatTask == nil && !model.experimentalFriendsCleanupUnconfirmed
            button.widthAnchor.constraint(equalToConstant: 26).isActive = true
            stack.addArrangedSubview(button)
        }
        let chatWidth: CGFloat = canChat ? 36 : 0
        if row.isInGame {
            let icon = ProductIconView()
            icon.letter = String(row.visibleTitles.first?.prefix(1) ?? "G")
            let artwork = row.artworkProductCode.map { model.artwork(productCode: $0) }
            icon.file = artwork?.icon
            icon.toolTip = row.visibleTitles.joined(separator: " · ")
            icon.widthAnchor.constraint(equalToConstant: 30).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 30).isActive = true
            stack.addArrangedSubview(icon)
            let cell = NSView()
            cell.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor), stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                stack.topAnchor.constraint(equalTo: cell.topAnchor), stack.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
            ])
            if let picture = artwork?.picture {
                let banner = BannerView(); banner.strength = 0.75
                banner.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(banner, positioned: .below, relativeTo: stack)
                NSLayoutConstraint.activate([
                    banner.widthAnchor.constraint(equalTo: cell.widthAnchor, multiplier: BannerView.share, constant: 16 * BannerView.share),
                    banner.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: 8),
                    banner.topAnchor.constraint(equalTo: cell.topAnchor, constant: 2),
                    banner.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -2),
                ])
                banner.show(picture: picture)
            }
            text.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -104 - chatWidth).isActive = true
            add(cell)
        } else {
            text.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -64 - chatWidth).isActive = true
            add(stack)
        }
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

}

@MainActor private final class FriendChatButton: NSButton {
    var row: FriendPresenceRow?
}

@MainActor private final class FriendsMonogram: NSView {
    private let name: String
    private let color: NSColor
    init(name: String, color: NSColor) { self.name = name; self.color = color; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternarySystemFill.setFill(); NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
        let string = String(name.prefix(1)).uppercased() as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]
        let size = string.size(withAttributes: attrs)
        string.draw(at: NSPoint(x: (bounds.width-size.width)/2, y: (bounds.height-size.height)/2), withAttributes: attrs)
        NSColor.windowBackgroundColor.setFill(); NSBezierPath(ovalIn: NSRect(x: bounds.maxX-10, y: 0, width: 11, height: 11)).fill()
        color.setFill(); NSBezierPath(ovalIn: NSRect(x: bounds.maxX-8, y: 2, width: 7, height: 7)).fill()
    }
}

enum FriendsPanelFailure: Error {
    case unavailable, gamesRunning, accountChanged
    var message: String {
        switch self {
        case .unavailable: "Friends currently needs a saved Americas WoW login. Your login has not been changed."
        case .gamesRunning: "Close Blizzard games and the official Battle.net launcher before refreshing friends."
        case .accountChanged: "The active account changed. Refresh again for the current account."
        }
    }
}

/// Short lists begin at the top of the scroll view, like a native friends list.
@MainActor private final class FriendsListStack: NSStackView {
    override var isFlipped: Bool { true }
}
