import Foundation

/// Kinds of problems Writely reports. Colour and wording in the UI follow this.
enum IssueCategory: String, Codable, CaseIterable {
    case spelling
    case grammar
    case punctuation
    case style

    var title: String {
        switch self {
        case .spelling: "Spelling"
        case .grammar: "Grammar"
        case .punctuation: "Punctuation"
        case .style: "Clarity"
        }
    }
}

/// One suggestion inside a piece of text. `location`/`length` are UTF-16
/// offsets (NSString / JavaScript / Accessibility all use UTF-16).
struct Issue: Identifiable, Codable, Hashable {
    var id: String
    var location: Int
    var length: Int
    var original: String
    var replacements: [String]
    var message: String
    var shortMessage: String
    var category: IssueCategory
    var ruleID: String

    var range: NSRange { NSRange(location: location, length: length) }
    var end: Int { location + length }

    func shifted(by delta: Int) -> Issue {
        var copy = self
        copy.location += delta
        copy.id = "\(ruleID):\(copy.location):\(original)"
        return copy
    }

    /// Stable identity for "ignore this" that survives re-checks of the same text.
    var ignoreKey: String { "\(ruleID)|\(original.lowercased())" }
}

/// AI writing actions. `fix` keeps wording; the others rewrite.
enum RewriteMode: String, Codable, CaseIterable, Identifiable {
    case fix
    case improve
    case professional
    case friendly
    case concise
    case expand

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fix: "Fix grammar"
        case .improve: "Improve"
        case .professional: "Professional"
        case .friendly: "Friendly"
        case .concise: "Shorter"
        case .expand: "Longer"
        }
    }

    var symbol: String {
        switch self {
        case .fix: "checkmark.seal"
        case .improve: "sparkles"
        case .professional: "briefcase"
        case .friendly: "face.smiling"
        case .concise: "arrow.down.right.and.arrow.up.left"
        case .expand: "arrow.up.left.and.arrow.down.right"
        }
    }

    var instruction: String {
        switch self {
        case .fix:
            "Correct the spelling, grammar, capitalization and punctuation of the text. Change as few words as possible and keep the author's wording, tone, meaning and formatting."
        case .improve:
            "Rewrite the text so it is clear, fluent and natural, fixing every grammar and spelling mistake. Keep the author's meaning, point of view and roughly the same length."
        case .professional:
            "Rewrite the text in a polished, confident, professional tone suitable for work email. Fix all mistakes. Keep the meaning and point of view."
        case .friendly:
            "Rewrite the text in a warm, friendly, conversational tone. Fix all mistakes. Keep the meaning and point of view."
        case .concise:
            "Rewrite the text to be noticeably shorter and more direct, removing filler and redundancy. Fix all mistakes. Keep every important point."
        case .expand:
            "Rewrite the text with a little more detail and smoother flow, about one and a half times as long. Fix all mistakes. Do not invent facts."
        }
    }
}

struct CheckResult: Codable {
    var issues: [Issue]
    var engine: String
}

enum TextUtil {
    static func wordCount(_ text: String) -> Int {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, _, _, _ in
            count += 1
        }
        return count
    }

    /// The paragraph (newline-delimited block) containing a UTF-16 offset.
    static func paragraphRange(in text: NSString, around location: Int) -> NSRange {
        let clamped = max(0, min(location, text.length))
        return text.paragraphRange(for: NSRange(location: clamped, length: 0))
    }

    /// A window of text around `location` that is at most `limit` UTF-16 units,
    /// expanded to whole paragraphs where possible. Used so huge documents are
    /// checked in a slice near the caret instead of all at once.
    static func checkWindow(in text: NSString, around location: Int, limit: Int) -> NSRange {
        if text.length <= limit { return NSRange(location: 0, length: text.length) }
        var range = paragraphRange(in: text, around: location)
        while range.length < limit {
            var grew = false
            if range.location > 0 {
                let previous = paragraphRange(in: text, around: range.location - 1)
                if range.length + previous.length <= limit {
                    range = NSUnionRange(range, previous)
                    grew = true
                }
            }
            if NSMaxRange(range) < text.length {
                let next = paragraphRange(in: text, around: NSMaxRange(range))
                if range.length + next.length <= limit {
                    range = NSUnionRange(range, next)
                    grew = true
                }
            }
            if !grew { break }
        }
        if range.length > limit {
            let start = max(0, min(location - limit / 2, text.length - limit))
            range = NSRange(location: start, length: limit)
        }
        return range
    }

    /// Replace issues back-to-front so earlier offsets stay valid.
    static func applying(_ issues: [Issue], to text: String) -> String {
        var result = text as NSString
        for issue in issues.sorted(by: { $0.location > $1.location }) {
            guard let replacement = issue.replacements.first,
                  NSMaxRange(issue.range) <= result.length,
                  result.substring(with: issue.range) == issue.original else { continue }
            result = result.replacingCharacters(in: issue.range, with: replacement) as NSString
        }
        return result as String
    }

    /// The smallest differing span between two strings, in `original`'s UTF-16 offsets.
    static func changedRange(from original: String, to replacement: String) -> NSRange? {
        let a = original as NSString, b = replacement as NSString
        var prefix = 0
        while prefix < a.length, prefix < b.length, a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < a.length - prefix, suffix < b.length - prefix,
              a.character(at: a.length - 1 - suffix) == b.character(at: b.length - 1 - suffix) { suffix += 1 }
        let length = a.length - prefix - suffix
        if length <= 0 && b.length == a.length { return nil }
        return NSRange(location: prefix, length: max(0, length))
    }
}
