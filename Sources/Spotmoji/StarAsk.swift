import AppKit

@MainActor
final class StarAsk {
    static let repo = "omarshahine/spotmoji"
    static let url = URL(string: "https://github.com/\(repo)")!
    static let countKey = "pasteCount"
    static let askedKey = "starAsked"
    static let pendingKey = "starAskPending"

    private let defaults: UserDefaults
    private let run: ([String]) async -> Int32?
    private let openURL: (URL) -> Void
    private let eligibleAtLaunch: Bool
    private var generation = 0
    private var starring = false
    private var refreshing = false
    private(set) var starred = false
    var onChange: (() -> Void)?

    var pending: Bool { defaults.bool(forKey: Self.pendingKey) }

    init(
        defaults: UserDefaults = .standard,
        run: @escaping ([String]) async -> Int32? = GitHubCLI.run,
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.defaults = defaults
        self.run = run
        self.openURL = openURL
        eligibleAtLaunch = defaults.integer(forKey: Self.countKey) >= 5
        // A note abandoned by quitting is still a completed, one-time ask.
        defaults.set(false, forKey: Self.pendingKey)
    }

    func recordPaste() {
        defaults.set(defaults.integer(forKey: Self.countKey) + 1, forKey: Self.countKey)
    }

    func refresh(allowAsk: Bool) async {
        guard !starring, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        generation += 1
        let started = generation
        let result = await run(["api", "user/starred/\(Self.repo)"])
        guard started == generation else { return }
        starred = result == 0
        if starred {
            defaults.set(true, forKey: Self.askedKey)
            defaults.set(false, forKey: Self.pendingKey)
        } else if allowAsk, eligibleAtLaunch, !defaults.bool(forKey: Self.askedKey) {
            // Persist before making the banner visible, including when gh is unavailable.
            defaults.set(true, forKey: Self.askedKey)
            defaults.set(true, forKey: Self.pendingKey)
        }
        onChange?()
    }

    func dismiss() {
        defaults.set(false, forKey: Self.pendingKey)
        onChange?()
    }

    func star(beforeOpeningBrowser: () -> Void = {}) async {
        guard !starring else { return }
        starring = true
        generation += 1
        defaults.set(true, forKey: Self.askedKey)
        dismiss()
        let result = await run(["api", "-X", "PUT", "user/starred/\(Self.repo)"])
        generation += 1
        starring = false
        if result == 0 {
            starred = true
        } else {
            beforeOpeningBrowser()
            openURL(Self.url)
        }
        onChange?()
    }
}

/// Finder launches do not inherit the shell PATH.
enum GitHubCLI {
    static func run(_ arguments: [String]) async -> Int32? {
        guard let path = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            process.terminationHandler = {
                continuation.resume(returning: $0.terminationReason == .exit ? $0.terminationStatus : nil)
            }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(returning: nil)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                if process.isRunning { process.terminate() }
            }
        }
    }
}
