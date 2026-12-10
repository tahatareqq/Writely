import AppKit
import Combine
import ServiceManagement

/// All user preferences, persisted in UserDefaults.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard

    @Published var liveChecking: Bool { didSet { defaults.set(liveChecking, forKey: "liveChecking") } }
    @Published var aiEnabled: Bool { didSet { defaults.set(aiEnabled, forKey: "aiEnabled") } }
    @Published var preferredModel: String { didSet { defaults.set(preferredModel, forKey: "preferredModel") } }
    @Published var language: String { didSet { defaults.set(language, forKey: "language") } }
    @Published var pickyMode: Bool { didSet { defaults.set(pickyMode, forKey: "pickyMode") } }
    @Published var disabledApps: [String] { didSet { defaults.set(disabledApps, forKey: "disabledApps") } }
    @Published var ignoredRules: [String] { didSet { defaults.set(ignoredRules, forKey: "ignoredRules") } }
    @Published var checkInBrowsers: Bool { didSet { defaults.set(checkInBrowsers, forKey: "checkInBrowsers") } }

    private init() {
        defaults.register(defaults: [
            "liveChecking": true,
            "aiEnabled": true,
            "preferredModel": "",
            "language": "en-US",
            "pickyMode": false,
            "checkInBrowsers": true
        ])
        // Carry over the old app's live-checking choice the first time.
        if defaults.object(forKey: "liveChecking") == nil,
           defaults.object(forKey: "WritelyLiveCheckingEnabled") != nil {
            defaults.set(defaults.bool(forKey: "WritelyLiveCheckingEnabled"), forKey: "liveChecking")
        }
        liveChecking = defaults.bool(forKey: "liveChecking")
        aiEnabled = defaults.bool(forKey: "aiEnabled")
        preferredModel = defaults.string(forKey: "preferredModel") ?? ""
        language = defaults.string(forKey: "language") ?? "en-US"
        pickyMode = defaults.bool(forKey: "pickyMode")
        disabledApps = defaults.stringArray(forKey: "disabledApps") ?? AppSettings.defaultDisabledApps
        ignoredRules = defaults.stringArray(forKey: "ignoredRules") ?? []
        checkInBrowsers = defaults.bool(forKey: "checkInBrowsers")
    }

    /// Apps where live underlines get in the way (code editors, terminals, editing suites).
    static let defaultDisabledApps = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.apple.dt.Xcode",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed",
        "com.adobe.PremierePro", "com.apple.finder", "com.1password.1password",
        "com.apple.keychainaccess", "com.anthropic.claudefordesktop"
    ]

    func isAppDisabled(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return disabledApps.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    func setApp(_ bundleID: String, disabled: Bool) {
        disabledApps.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
        if disabled { disabledApps.append(bundleID) }
    }

    func ignoreRule(_ ruleID: String) {
        guard !ignoredRules.contains(ruleID) else { return }
        ignoredRules.append(ruleID)
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Writely: launch at login change failed: \(error.localizedDescription)")
            }
        }
    }
}

/// Words the user has taught Writely. Stored one per line so it is easy to edit by hand
/// and shared with the old app's file location.
@MainActor
final class UserDictionary: ObservableObject {
    static let shared = UserDictionary()

    @Published private(set) var words: Set<String> = []
    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Writely", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        fileURL = support.appendingPathComponent("user_dictionary.txt")
        load()
    }

    var sortedWords: [String] { words.sorted() }

    func contains(_ word: String) -> Bool {
        words.contains(Self.normalize(word))
    }

    func add(_ word: String) {
        let clean = Self.normalize(word)
        guard !clean.isEmpty, !words.contains(clean) else { return }
        words.insert(clean)
        NSSpellChecker.shared.learnWord(clean)
        save()
    }

    func remove(_ word: String) {
        let clean = Self.normalize(word)
        guard words.remove(clean) != nil else { return }
        NSSpellChecker.shared.unlearnWord(clean)
        save()
    }

    private static func normalize(_ word: String) -> String {
        word.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
    }

    private func load() {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        words = Set(content.split(whereSeparator: \.isNewline).map { Self.normalize(String($0)) }.filter { !$0.isEmpty })
    }

    private func save() {
        try? (sortedWords.joined(separator: "\n") + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
    }
}
