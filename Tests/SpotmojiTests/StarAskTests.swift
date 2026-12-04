import AppKit
import XCTest
@testable import Spotmoji

@MainActor
final class StarAskTests: XCTestCase {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "SpotmojiTests.Stars.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    func testFifthPasteWaitsForNextLaunchAndDismissalSurvivesRelaunch() async {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = StarAsk(defaults: defaults, run: { _ in 1 })
        for _ in 0..<5 { first.recordPaste() }
        XCTAssertEqual(defaults.integer(forKey: StarAsk.countKey), 5)
        await first.refresh(allowAsk: true)
        XCTAssertFalse(first.pending)

        let second = StarAsk(defaults: defaults, run: { _ in 1 })
        await second.refresh(allowAsk: false) // Invisible Spotlight launch.
        XCTAssertFalse(second.pending)
        XCTAssertFalse(defaults.bool(forKey: StarAsk.askedKey))
        await second.refresh(allowAsk: true)
        XCTAssertTrue(second.pending)
        XCTAssertTrue(defaults.bool(forKey: StarAsk.askedKey))
        second.dismiss()
        await second.refresh(allowAsk: true)
        XCTAssertFalse(second.pending)
        let third = StarAsk(defaults: defaults, run: { _ in 1 })
        await third.refresh(allowAsk: true)
        XCTAssertFalse(third.pending)
    }

    func testQuittingWithNoteVisibleDoesNotRepeatIt() async {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(5, forKey: StarAsk.countKey)
        let first = StarAsk(defaults: defaults, run: { _ in nil })
        await first.refresh(allowAsk: true)
        XCTAssertTrue(first.pending)
        let next = StarAsk(defaults: defaults, run: { _ in nil })
        await next.refresh(allowAsk: true)
        XCTAssertFalse(next.pending)
    }

    func testExistingStargazerIsNeverAskedEvenAfterUnstarring() async {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(5, forKey: StarAsk.countKey)
        var status: Int32 = 0
        let stars = StarAsk(defaults: defaults, run: { _ in status })
        await stars.refresh(allowAsk: true)
        XCTAssertTrue(stars.starred)
        XCTAssertFalse(stars.pending)
        status = 1
        await stars.refresh(allowAsk: true)
        XCTAssertFalse(stars.starred)
        XCTAssertFalse(stars.pending)
    }

    func testStarUsesPUTAndMissingOrFailedCLIOpensBrowser() async {
        for result: Int32? in [0, 1, nil] {
            let (defaults, name) = isolatedDefaults()
            defer { defaults.removePersistentDomain(forName: name) }
            var arguments: [String] = []
            var opened: [URL] = []
            var browserHandoffs = 0
            let stars = StarAsk(defaults: defaults, run: {
                arguments = $0
                return result
            }, openURL: { opened.append($0) })
            await stars.star(beforeOpeningBrowser: { browserHandoffs += 1 })
            XCTAssertEqual(arguments, ["api", "-X", "PUT", "user/starred/omarshahine/spotmoji"])
            XCTAssertEqual(stars.starred, result == 0)
            XCTAssertEqual(opened, result == 0 ? [] : [StarAsk.url])
            XCTAssertEqual(browserHandoffs, result == 0 ? 0 : 1)
            XCTAssertTrue(defaults.bool(forKey: StarAsk.askedKey))
            XCTAssertFalse(stars.pending)
        }
    }

    func testOldRefreshCannotOverwriteStarAction() async {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(5, forKey: StarAsk.countKey)
        var statusContinuation: CheckedContinuation<Int32?, Never>?
        let stars = StarAsk(defaults: defaults, run: { arguments in
            if arguments.contains("PUT") { return 0 }
            return await withCheckedContinuation { statusContinuation = $0 }
        })
        let check = Task { await stars.refresh(allowAsk: true) }
        while statusContinuation == nil { await Task.yield() }
        await stars.star()
        statusContinuation?.resume(returning: 1)
        await check.value
        XCTAssertTrue(stars.starred)
        XCTAssertFalse(stars.pending)
    }

    func testPickerNotePreservesSearchSelectionAndRendersEvidence() async throws {
        _ = NSApplication.shared
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(5, forKey: StarAsk.countKey)
        let stars = StarAsk(defaults: defaults, run: { _ in 1 })
        var chosen: EmojiItem?
        let picker = PickerWindowController(
            items: try EmojiStore.load(), onChoose: { chosen = $0 }, onCancel: {},
            onCheckForUpdates: {}, starAsk: stars
        )
        let window = try XCTUnwrap(picker.window)
        window.appearance = NSAppearance(named: .aqua)
        picker.updatePermissionStatus()
        let root = try XCTUnwrap(window.contentView)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        let search = try XCTUnwrap(descendants(root).compactMap { $0 as? NSSearchField }.first)
        let table = try XCTUnwrap(descendants(root).compactMap { $0 as? NSTableView }.first)
        search.stringValue = "heart"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        window.makeFirstResponder(search)
        let responder = window.firstResponder
        let initialFrame = window.frame
        await stars.refresh(allowAsk: true)
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(stars.pending)
        XCTAssertEqual(descendants(root).compactMap { $0 as? NSButton }
            .filter { $0.title == "Star on GitHub" && !$0.isHidden }.count, 1)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertTrue(window.firstResponder === responder)
        XCTAssertEqual(search.stringValue, "heart")
        XCTAssertEqual(window.frame.height, initialFrame.height + 108)
        await stars.refresh(allowAsk: true)
        XCTAssertEqual(window.frame.height, initialFrame.height + 108)

        if let path = ProcessInfo.processInfo.environment["SPOTMOJI_NOTE_SCREENSHOT"] {
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: path))
        }

        let dismiss = try XCTUnwrap(descendants(root).compactMap { $0 as? NSButton }.first { $0.title == "No Thanks" })
        dismiss.performClick(nil)
        XCTAssertFalse(stars.pending)
        XCTAssertEqual(window.frame, initialFrame)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertTrue(picker.control(search, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertNotNil(chosen)
    }

    func testStarHandoffGateEndsWhenPickerRegainsFocus() {
        var gate = PickerDismissalGate()
        gate.beginStarring()
        XCTAssertFalse(gate.claimDismissal(automatically: true))
        gate.finishTemporaryInteraction()
        XCTAssertTrue(gate.claimDismissal(automatically: true))
    }

    func testDeveloperPhotoUsesPackagedResourceResolver() throws {
        let url = try XCTUnwrap(EmojiStore.resourceBundle().url(forResource: "Omar", withExtension: "jpg"))
        XCTAssertNotNil(NSImage(contentsOf: url))
    }

    func testSimultaneousPickerAndActivationRefreshShareOneCheck() async {
        let (defaults, name) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        var calls = 0
        var continuation: CheckedContinuation<Int32?, Never>?
        let stars = StarAsk(defaults: defaults, run: { _ in
            calls += 1
            return await withCheckedContinuation { continuation = $0 }
        })
        let first = Task { await stars.refresh(allowAsk: true) }
        while continuation == nil { await Task.yield() }
        await stars.refresh(allowAsk: true)
        XCTAssertEqual(calls, 1)
        continuation?.resume(returning: 1)
        await first.value
    }
}
