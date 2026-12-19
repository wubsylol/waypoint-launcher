import AppKit
import WaypointCore

@MainActor
final class FriendsChatView: NSStackView, NSTextFieldDelegate {
    let title = NSTextField.label(.body)
    let back = NSButton(title: "Friends", target: nil, action: nil)
    let refresh = NSButton()
    let composer = NSTextField(string: "")
    let send = NSButton(title: "Send", target: nil, action: nil)
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let transcript = NSTextView.scrollableTextView()
    private var busy = false
    private var available = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .vertical
        alignment = .leading
        spacing = 10
        edgeInsets = NSEdgeInsets(top: 16, left: 14, bottom: 12, right: 14)
        back.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        back.imagePosition = .imageLeading
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh messages")
        refresh.imagePosition = .imageOnly
        refresh.bezelStyle = .texturedRounded
        refresh.setAccessibilityLabel("Refresh messages")
        let heading = NSStackView(views: [back, title, NSView(), refresh])
        heading.alignment = .centerY
        heading.spacing = 8

        if let text = transcript.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = true
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 4, height: 6)
            text.setAccessibilityLabel("Conversation")
        }
        transcript.drawsBackground = false
        transcript.hasVerticalScroller = true
        transcript.autohidesScrollers = true
        transcript.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        feedback.font = .systemFont(ofSize: 12)
        feedback.textColor = .secondaryLabelColor
        composer.placeholderString = "Message"
        composer.setAccessibilityLabel("Message")
        composer.delegate = self
        composer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let controls = NSStackView(views: [composer, send])
        controls.alignment = .centerY
        for element in [heading, transcript, feedback, controls] {
            addArrangedSubview(element)
            element.widthAnchor.constraint(equalTo: widthAnchor, constant: -28).isActive = true
        }
        setState(busy: false, available: true, feedback: "")
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setState(busy: Bool, available: Bool, feedback: String) {
        self.busy = busy
        self.available = available
        self.feedback.stringValue = feedback
        self.feedback.isHidden = feedback.isEmpty
        composer.isEnabled = available && !busy
        refresh.isEnabled = available && !busy
        updateSend()
    }

    func show(_ messages: [FriendWhisper], peer: String) {
        guard let view = transcript.documentView as? NSTextView else { return }
        let content = NSMutableAttributedString()
        for message in messages {
            content.append(NSAttributedString(string: message.sentByMe ? "You\n" : "\(peer)\n",
                attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]))
            content.append(NSAttributedString(string: message.text + "\n\n",
                attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]))
        }
        view.textStorage?.setAttributedString(content)
        view.scrollRangeToVisible(NSRange(location: content.length, length: 0))
    }

    func controlTextDidChange(_ notification: Notification) { updateSend() }

    private func updateSend() {
        let text = composer.stringValue
        send.isEnabled = available && !busy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 255
    }
}
