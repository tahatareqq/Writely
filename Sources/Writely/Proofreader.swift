import AppKit

/// Turns text into a clean list of issues: LanguageTool first, the macOS spell
/// checker as backup, then user dictionary / ignored rules / overlaps filtered out.
@MainActor
final class Proofreader {
    static let shared = Proofreader()

    private(set) var lastEngine = "none"
    private var cache: [String: [Issue]] = [:]
    private var cacheOrder: [String] = []

    private static let knownWords: Set<String> = [
        "writely", "chatgpt", "openai", "gemini", "claude", "anthropic", "macos", "ios", "ipados",
        "iphone", "ipad", "github", "youtube", "tiktok", "whatsapp", "linkedin", "ollama", "qwen",
        "llm", "api", "url", "json", "html", "css", "javascript", "typescript", "app", "apps", "ok", "okay"
    ]

    func check(_ text: String) async -> [Issue] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }
        let settings = AppSettings.shared
        let key = "\(settings.language)|\(settings.pickyMode)|\(settings.ignoredRules.count)|\(text)"
        if let cached = cache[key] { return filter(cached, in: text) }

        var issues: [Issue]
        if let fromLT = await LanguageToolServer.shared.check(
            text,
            language: settings.language,
            picky: settings.pickyMode,
            disabledRules: settings.ignoredRules
        ) {
            issues = fromLT
            lastEngine = "LanguageTool"
        } else {
            issues = Self.systemChecks(in: text)
            lastEngine = "macOS spell checker"
        }
        remember(issues, for: key)
        return filter(issues, in: text)
    }

    func invalidateCache() {
        cache.removeAll()
        cacheOrder.removeAll()
    }

    private func remember(_ issues: [Issue], for key: String) {
        cache[key] = issues
        cacheOrder.append(key)
        if cacheOrder.count > 300 {
            cache.removeValue(forKey: cacheOrder.removeFirst())
        }
    }

    private func filter(_ issues: [Issue], in text: String) -> [Issue] {
        let dictionary = UserDictionary.shared
        let ignored = Set(AppSettings.shared.ignoredRules)
        let nsText = text as NSString
        let kept = issues.filter { issue in
            if ignored.contains(issue.ruleID) { return false }
            if issue.category == .spelling {
                let word = issue.original
                if dictionary.contains(word) || Self.knownWords.contains(word.lowercased()) { return false }
                if Self.looksLikeCodeOrHandle(word, in: nsText, at: issue.range) { return false }
            }
            return true
        }
        return Self.removingOverlaps(kept)
    }

    /// URLs, emails, @handles, #tags, file names and camelCase identifiers aren't prose.
    private static func looksLikeCodeOrHandle(_ word: String, in text: NSString, at range: NSRange) -> Bool {
        var start = range.location, end = NSMaxRange(range)
        let separators = CharacterSet.whitespacesAndNewlines
        while start > 0, let scalar = UnicodeScalar(text.character(at: start - 1)), !separators.contains(scalar) { start -= 1 }
        while end < text.length, let scalar = UnicodeScalar(text.character(at: end)), !separators.contains(scalar) { end += 1 }
        let token = text.substring(with: NSRange(location: start, length: end - start))
        if token.contains("://") || token.hasPrefix("www.") || token.contains("@") || token.hasPrefix("#") { return true }
        if token.range(of: #"\.[a-z]{2,4}$"#, options: .regularExpression) != nil, !token.hasSuffix(".") { return true }
        if word.range(of: #"[a-z][A-Z]"#, options: .regularExpression) != nil { return true }
        if word.range(of: #"\d"#, options: .regularExpression) != nil { return true }
        if word.contains("_") { return true }
        return false
    }

    private static func removingOverlaps(_ issues: [Issue]) -> [Issue] {
        var result: [Issue] = []
        for issue in issues.sorted(by: { $0.location < $1.location || ($0.location == $1.location && $0.length > $1.length) }) {
            if let last = result.last, issue.location < last.end {
                // Keep the spelling one when they collide; it's the more concrete fix.
                if issue.category == .spelling && last.category != .spelling {
                    result[result.count - 1] = issue
                }
                continue
            }
            result.append(issue)
        }
        return result
    }

    /// Backup when LanguageTool isn't installed or can't start.
    static func systemChecks(in text: String) -> [Issue] {
        let checker = NSSpellChecker.shared
        let nsText = text as NSString
        let tag = NSSpellChecker.uniqueSpellDocumentTag()
        defer { checker.closeSpellDocument(withTag: tag) }
        let results = checker.check(
            text,
            range: NSRange(location: 0, length: nsText.length),
            types: NSTextCheckingResult.CheckingType.spelling.rawValue | NSTextCheckingResult.CheckingType.grammar.rawValue,
            options: nil,
            inSpellDocumentWithTag: tag,
            orthography: nil,
            wordCount: nil
        )
        var issues: [Issue] = []
        for result in results {
            if result.resultType == .spelling {
                let range = result.range
                guard NSMaxRange(range) <= nsText.length else { continue }
                let word = nsText.substring(with: range)
                let guesses = checker.guesses(forWordRange: range, in: text, language: nil, inSpellDocumentWithTag: tag) ?? []
                issues.append(Issue(
                    id: "MAC_SPELLING:\(range.location):\(word)",
                    location: range.location, length: range.length, original: word,
                    replacements: Array(guesses.prefix(5)),
                    message: "“\(word)” may be misspelled.", shortMessage: "Spelling",
                    category: .spelling, ruleID: "MAC_SPELLING"
                ))
            } else if result.resultType == .grammar, let details = result.grammarDetails {
                for detail in details {
                    guard let value = detail[NSGrammarRange] as? NSValue else { continue }
                    var range = value.rangeValue
                    range.location += result.range.location
                    guard range.length > 0, NSMaxRange(range) <= nsText.length else { continue }
                    let original = nsText.substring(with: range)
                    issues.append(Issue(
                        id: "MAC_GRAMMAR:\(range.location):\(original)",
                        location: range.location, length: range.length, original: original,
                        replacements: Array(((detail[NSGrammarCorrections] as? [String]) ?? []).prefix(5)),
                        message: (detail[NSGrammarUserDescription] as? String) ?? "Possible grammar problem.",
                        shortMessage: "Grammar", category: .grammar, ruleID: "MAC_GRAMMAR"
                    ))
                }
            }
        }
        return issues
    }
}
