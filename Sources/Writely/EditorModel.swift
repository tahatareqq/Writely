import AppKit
import Combine

/// State behind the main editor window.
@MainActor
final class EditorModel: ObservableObject {
    static let shared = EditorModel()

    @Published var text: String = "" {
        didSet {
            guard text != oldValue else { return }
            scheduleCheck()
            scheduleSave()
        }
    }
    @Published private(set) var issues: [Issue] = []
    @Published var selectedIssueID: String?
    @Published private(set) var isChecking = false
    @Published private(set) var engine = ""

    // AI
    @Published private(set) var aiBusyMode: RewriteMode?
    @Published var aiResult: AIResult?
    @Published var aiError: String?

    /// Set by the text view so actions can target the current selection.
    var selectedRange = NSRange(location: 0, length: 0)
    /// The text view applies edits through this so undo works.
    var replaceHandler: ((NSRange, String) -> Void)?

    private var ignoredKeys = Set<String>()
    private var checkTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    struct AIResult: Identifiable {
        let id = UUID()
        let mode: RewriteMode
        let range: NSRange
        let original: String
        let rewritten: String
    }

    private init() {
        text = UserDefaults.standard.string(forKey: "editorDraft") ?? ""
    }

    var visibleIssues: [Issue] { issues.filter { !ignoredKeys.contains($0.ignoreKey) } }
    var selectedIssue: Issue? { visibleIssues.first { $0.id == selectedIssueID } }

    var wordCount: Int { TextUtil.wordCount(text) }
    var characterCount: Int { text.count }
    var readingTime: String {
        let minutes = Double(wordCount) / 230
        return minutes < 1 ? "< 1 min" : "\(Int(minutes.rounded())) min"
    }

    /// 0–100: issues per 100 words, weighted by how serious each kind is.
    var score: Int {
        let words = max(wordCount, 1)
        guard wordCount >= 3 else { return 100 }
        let weight = visibleIssues.reduce(0.0) { sum, issue in
            switch issue.category {
            case .spelling: sum + 3
            case .grammar: sum + 3
            case .punctuation: sum + 1.5
            case .style: sum + 1
            }
        }
        let perHundred = weight / Double(words) * 100
        return max(0, min(100, Int((100 - perHundred * 0.9).rounded())))
    }

    func count(of category: IssueCategory) -> Int {
        visibleIssues.filter { $0.category == category }.count
    }

    // MARK: - Checking

    func scheduleCheck(delay: Duration = .milliseconds(450)) {
        checkTask?.cancel()
        let snapshot = text
        guard !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            issues = []
            isChecking = false
            return
        }
        checkTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.isChecking = true
            let found = await Proofreader.shared.check(snapshot)
            guard !Task.isCancelled, self.text == snapshot else { return }
            self.issues = found
            self.engine = Proofreader.shared.lastEngine
            self.isChecking = false
            if let selected = self.selectedIssueID, !found.contains(where: { $0.id == selected }) {
                self.selectedIssueID = nil
            }
        }
    }

    /// Keep underlines aligned while the user types, before the next check returns.
    func textWillChange(in range: NSRange, replacementLength: Int) {
        let delta = replacementLength - range.length
        issues = issues.compactMap { issue in
            if issue.end <= range.location { return issue }
            if issue.location >= NSMaxRange(range) { return issue.shifted(by: delta) }
            return nil
        }
    }

    // MARK: - Actions

    func apply(_ issue: Issue, replacement: String) {
        let ns = text as NSString
        guard NSMaxRange(issue.range) <= ns.length, ns.substring(with: issue.range) == issue.original else {
            scheduleCheck(delay: .zero)
            return
        }
        replace(issue.range, with: replacement)
        selectNextIssue(after: issue)
    }

    func ignore(_ issue: Issue) {
        ignoredKeys.insert(issue.ignoreKey)
        selectNextIssue(after: issue)
        objectWillChange.send()
    }

    func addToDictionary(_ issue: Issue) {
        UserDictionary.shared.add(issue.original)
        Proofreader.shared.invalidateCache()
        issues.removeAll { $0.category == .spelling && $0.original.lowercased() == issue.original.lowercased() }
        selectNextIssue(after: issue)
    }

    func disableRule(_ issue: Issue) {
        AppSettings.shared.ignoreRule(issue.ruleID)
        Proofreader.shared.invalidateCache()
        issues.removeAll { $0.ruleID == issue.ruleID }
        selectNextIssue(after: issue)
    }

    func acceptAll() {
        let fixable = visibleIssues.filter { !$0.replacements.isEmpty }
        guard !fixable.isEmpty else { return }
        let updated = TextUtil.applying(fixable, to: text)
        replace(NSRange(location: 0, length: (text as NSString).length), with: updated)
    }

    private func selectNextIssue(after issue: Issue) {
        let remaining = visibleIssues.filter { $0.id != issue.id }
        selectedIssueID = remaining.first(where: { $0.location > issue.location })?.id ?? remaining.first?.id
    }

    private func replace(_ range: NSRange, with replacement: String) {
        if let replaceHandler {
            replaceHandler(range, replacement)
        } else {
            text = (text as NSString).replacingCharacters(in: range, with: replacement)
        }
    }

    // MARK: - AI

    func runAI(_ mode: RewriteMode) {
        guard aiBusyMode == nil else { return }
        let ns = text as NSString
        var range = selectedRange
        if range.length == 0 || NSMaxRange(range) > ns.length {
            range = NSRange(location: 0, length: ns.length)
        }
        let original = ns.substring(with: range)
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            aiError = "Type or select some text first."
            return
        }
        aiBusyMode = mode
        aiError = nil
        Task {
            defer { self.aiBusyMode = nil }
            do {
                let rewritten = try await AIEngine.shared.rewrite(original, mode: mode)
                let withEdges = AIEngine.preservingEdges(of: original, rewritten)
                if withEdges == original {
                    self.aiError = "Looks good — the AI had nothing to change."
                } else {
                    self.aiResult = AIResult(mode: mode, range: range, original: original, rewritten: withEdges)
                }
            } catch {
                self.aiError = error.localizedDescription
            }
        }
    }

    func acceptAIResult() {
        guard let result = aiResult else { return }
        let ns = text as NSString
        if NSMaxRange(result.range) <= ns.length, ns.substring(with: result.range) == result.original {
            replace(result.range, with: result.rewritten)
        } else if let found = ns.range(of: result.original) as NSRange?, found.location != NSNotFound {
            replace(found, with: result.rewritten)
        } else {
            aiError = "The text changed while the AI was working. Run it again."
        }
        aiResult = nil
    }

    func copyAIResult() {
        guard let result = aiResult else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.rewritten.trimmingCharacters(in: .whitespacesAndNewlines), forType: .string)
        aiResult = nil
    }

    // MARK: - Persistence

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = text
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(snapshot, forKey: "editorDraft")
        }
    }
}
