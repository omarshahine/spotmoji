import AppKit

final class PickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct PickerDismissalGate {
    enum Interaction {
        case idle
        case choosingEmoji
        case presentingUpdate
        case starring
    }

    private(set) var interaction: Interaction = .idle
    private(set) var hasDismissed = false

    mutating func reset() {
        interaction = .idle
        hasDismissed = false
    }

    mutating func beginChoosingEmoji() {
        interaction = .choosingEmoji
    }

    mutating func beginPresentingUpdate() {
        interaction = .presentingUpdate
    }

    mutating func beginStarring() {
        interaction = .starring
    }

    mutating func finishTemporaryInteraction() {
        interaction = .idle
    }

    mutating func claimDismissal(automatically: Bool) -> Bool {
        guard !hasDismissed else { return false }
        guard !automatically || interaction == .idle else { return false }
        hasDismissed = true
        return true
    }
}

@MainActor
final class PickerWindowController: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let allItems: [EmojiItem]
    private var filteredItems: [EmojiItem]
    private let onChoose: (EmojiItem) -> Void
    private let onCancel: () -> Void
    private let onCheckForUpdates: () -> Void

    private let searchField = NSSearchField()
    private let tableView = NSTableView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let updateButton = NSButton()
    private let starButton = NSButton()
    private let starNote = NSStackView()
    private let starAsk: StarAsk
    private var noteVisible = false
    private var dismissalGate = PickerDismissalGate()
    // NSEvent owns this opaque token and removeMonitor is safe during teardown.
    // The controller otherwise accesses it only on the main actor.
    nonisolated(unsafe) private var keyDownMonitor: Any?

    init(
        items: [EmojiItem],
        onChoose: @escaping (EmojiItem) -> Void,
        onCancel: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        starAsk: StarAsk
    ) {
        self.allItems = items
        self.filteredItems = Array(items.prefix(80))
        self.onChoose = onChoose
        self.onCancel = onCancel
        self.onCheckForUpdates = onCheckForUpdates
        self.starAsk = starAsk

        let panel = PickerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 450),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.isMovableByWindowBackground = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false

        super.init(window: panel)
        panel.delegate = self
        configureUI()
        starAsk.onChange = { [weak self] in self?.updateStarPresentation() }
        updateStarPresentation()
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isCommandW = modifiers.contains(.command)
                && event.charactersIgnoringModifiers?.lowercased() == "w"
            guard
                event.keyCode == 53 || isCommandW,
                let self,
                self.window?.isVisible == true,
                self.window?.isKeyWindow == true
            else { return event }

            self.dismissPicker()
            return nil
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
        }
    }

    func showPicker(searchQuery: String = "") {
        guard let window else { return }
        dismissalGate.reset()
        searchField.stringValue = searchQuery
        filteredItems = EmojiSearch.search(searchQuery, in: allItems)
        tableView.reloadData()
        select(row: filteredItems.isEmpty ? -1 : 0)
        updatePermissionStatus()

        if let screen = NSScreen.main {
            let frame = window.frame
            let visible = screen.visibleFrame
            let origin = NSPoint(
                x: visible.midX - frame.width / 2,
                y: visible.maxY - frame.height - min(100, visible.height * 0.12)
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(searchField)
        Task { await starAsk.refresh(allowAsk: true) }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        dismissalGate.finishTemporaryInteraction()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard dismissalGate.interaction == .idle else { return }

        // AppKit sends the resign notification while it is still transferring
        // focus. Waiting one run-loop turn lets us distinguish a click outside
        // Spotmoji from Sparkle presenting one of its own windows.
        DispatchQueue.main.async { [weak self] in
            guard
                let self,
                let pickerWindow = self.window,
                pickerWindow.isVisible,
                !NSApp.windows.contains(where: { $0 !== pickerWindow && $0.isVisible })
            else { return }

            self.dismissPicker(automatically: true)
        }
    }

    func showMessage(_ message: String) {
        statusLabel.stringValue = message
        statusLabel.textColor = .systemOrange
    }

    func showAvailableUpdate(version: String?) {
        guard let version else {
            updateButton.isHidden = true
            updateButton.title = ""
            return
        }

        updateButton.title = "Update to \(version)"
        updateButton.toolTip = "Download and install Spotmoji \(version)"
        updateButton.isHidden = false
    }

    func updatePermissionStatus() {
        if PasteCoordinator.isAccessibilityEnabled {
            statusLabel.stringValue = "↑↓ navigate   ↩ paste   esc close"
            statusLabel.textColor = .secondaryLabelColor
        } else {
            statusLabel.stringValue = "Enable Accessibility once to paste directly. Selection still copies."
            statusLabel.textColor = .systemOrange
        }
    }

    private func configureUI() {
        guard let window else { return }

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = effect

        searchField.placeholderString = "Search emoji…"
        searchField.controlSize = .large
        searchField.font = .systemFont(ofSize: 16, weight: .regular)
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("emoji"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 46
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(chooseSelected)

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        updateButton.bezelStyle = .accessoryBarAction
        updateButton.controlSize = .small
        updateButton.font = .systemFont(ofSize: 11, weight: .medium)
        updateButton.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Update")
        updateButton.imagePosition = .imageLeading
        updateButton.target = self
        updateButton.action = #selector(checkForUpdates)
        updateButton.isHidden = true

        starButton.title = "Star on GitHub"
        starButton.bezelStyle = .accessoryBarAction
        starButton.controlSize = .small
        starButton.font = .systemFont(ofSize: 11, weight: .medium)
        starButton.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
        starButton.imagePosition = .imageLeading
        starButton.target = self
        starButton.action = #selector(starOnGitHub)

        configureStarNote()
        let footer = NSStackView(views: [statusLabel, updateButton, starButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        effect.addSubview(searchField)
        effect.addSubview(separator)
        effect.addSubview(scrollView)
        let bottom = NSStackView(views: [starNote, footer])
        bottom.orientation = .vertical
        bottom.alignment = .leading
        bottom.spacing = 8
        bottom.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(bottom)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: effect.topAnchor, constant: 16),
            searchField.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            searchField.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            searchField.heightAnchor.constraint(equalToConstant: 48),

            separator.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            separator.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: effect.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 10),
            scrollView.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -10),
            scrollView.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -6),

            bottom.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 12),
            bottom.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -12),
            bottom.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -8),
            footer.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            starNote.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            footer.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    private func configureStarNote() {
        let photo = NSImageView()
        photo.image = EmojiStore.resourceBundle().url(forResource: "Omar", withExtension: "jpg")
            .flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(systemSymbolName: "person.crop.circle.fill", accessibilityDescription: "Omar")
        photo.imageScaling = .scaleProportionallyUpOrDown
        photo.wantsLayer = true
        photo.layer?.cornerRadius = 28
        photo.layer?.masksToBounds = true
        photo.setAccessibilityLabel("Omar, Spotmoji’s developer")
        NSLayoutConstraint.activate([
            photo.widthAnchor.constraint(equalToConstant: 56),
            photo.heightAnchor.constraint(equalToConstant: 56),
        ])
        let copy = NSTextField(wrappingLabelWithString: "Hey, I'm Omar, and I'm the developer of Spotmoji. If you love this app, please consider starring it on GitHub. I'll only ever ask this once.")
        copy.font = .systemFont(ofSize: 13)
        let star = NSButton(title: "Star on GitHub", target: self, action: #selector(starOnGitHub))
        star.bezelStyle = .rounded
        star.bezelColor = .controlAccentColor
        let dismiss = NSButton(title: "No Thanks", target: self, action: #selector(dismissStarNote))
        dismiss.bezelStyle = .rounded
        let buttons = NSStackView(views: [star, dismiss])
        buttons.spacing = 8
        let text = NSStackView(views: [copy, buttons])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 10
        starNote.setViews([photo, text], in: .leading)
        starNote.orientation = .horizontal
        starNote.alignment = .top
        starNote.spacing = 14
        starNote.edgeInsets = NSEdgeInsets(top: 12, left: 6, bottom: 8, right: 6)
        starNote.heightAnchor.constraint(equalToConstant: 100).isActive = true
        starNote.isHidden = true
    }

    private func updateStarPresentation() {
        starButton.isHidden = starAsk.starred || starAsk.pending
        let visible = starAsk.pending
        guard noteVisible != visible else { return }
        noteVisible = visible
        starNote.isHidden = !visible
        // Grow downwards so the search field and existing result rows stay put.
        if let window {
            var frame = window.frame
            let delta: CGFloat = visible ? 108 : -108
            frame.origin.y -= delta
            frame.size.height += delta
            window.setFrame(frame, display: true)
        }
    }

    @objc private func dismissStarNote() {
        starAsk.dismiss()
        window?.makeFirstResponder(searchField)
    }

    @objc private func starOnGitHub() {
        Task {
            await starAsk.star(beforeOpeningBrowser: { [weak self] in
                self?.dismissalGate.beginStarring()
            })
            // Issue #14: "Clicking Star on GitHub must not paste or quit.
            // Keep the picker open" also applies to browser fallback. Keep
            // this handoff protected until windowDidBecomeKey on return.
            if dismissalGate.interaction != .starring, window?.isKeyWindow == true {
                window?.makeFirstResponder(searchField)
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        filteredItems = EmojiSearch.search(searchField.stringValue, in: allItems)
        tableView.reloadData()
        select(row: filteredItems.isEmpty ? -1 : 0)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            select(row: min(max(tableView.selectedRow, -1) + 1, filteredItems.count - 1))
            return true
        case #selector(NSResponder.moveUp(_:)):
            select(row: max(tableView.selectedRow - 1, 0))
            return true
        case #selector(NSResponder.insertNewline(_:)):
            chooseSelected()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismissPicker()
            return true
        default:
            return false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredItems.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = filteredItems[row]
        let cell = NSTableCellView()

        let emoji = NSTextField(labelWithString: item.emoji)
        emoji.font = .systemFont(ofSize: 28)
        emoji.alignment = .center
        emoji.translatesAutoresizingMaskIntoConstraints = false

        let name = NSTextField(labelWithString: item.name)
        name.font = .systemFont(ofSize: 15, weight: .medium)
        name.lineBreakMode = .byTruncatingTail
        name.translatesAutoresizingMaskIntoConstraints = false
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let matchedAlias = item.matchedAlias(for: searchField.stringValue)
        let detail = NSTextField(labelWithString: matchedAlias ?? ":\(item.shortcode):")
        detail.font = matchedAlias == nil
            ? .monospacedSystemFont(ofSize: 12, weight: .regular)
            : .systemFont(ofSize: 12, weight: .regular)
        detail.textColor = matchedAlias == nil ? .tertiaryLabelColor : .secondaryLabelColor
        detail.alignment = .right
        detail.lineBreakMode = .byTruncatingMiddle
        detail.translatesAutoresizingMaskIntoConstraints = false
        detail.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        cell.addSubview(emoji)
        cell.addSubview(name)
        cell.addSubview(detail)
        NSLayoutConstraint.activate([
            emoji.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            emoji.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            emoji.widthAnchor.constraint(equalToConstant: 42),

            name.leadingAnchor.constraint(equalTo: emoji.trailingAnchor, constant: 12),
            name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: detail.leadingAnchor, constant: -12),

            detail.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -14),
            detail.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
        ])
        return cell
    }

    @objc private func chooseSelected() {
        let row = tableView.selectedRow
        guard filteredItems.indices.contains(row) else { return }
        dismissalGate.beginChoosingEmoji()
        onChoose(filteredItems[row])
    }

    @objc private func checkForUpdates() {
        dismissalGate.beginPresentingUpdate()
        onCheckForUpdates()
        DispatchQueue.main.async { [weak self] in
            guard self?.window?.isKeyWindow == true else { return }
            self?.dismissalGate.finishTemporaryInteraction()
        }
    }

    private func dismissPicker(automatically: Bool = false) {
        guard dismissalGate.claimDismissal(automatically: automatically) else { return }
        window?.orderOut(nil)
        onCancel()
    }

    private func select(row: Int) {
        guard row >= 0, filteredItems.indices.contains(row) else {
            tableView.deselectAll(nil)
            return
        }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }
}
