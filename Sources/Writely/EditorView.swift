import AppKit
import Combine
import SwiftUI

extension IssueCategory {
    var color: Color { Color(nsColor: nsColor) }
    var nsColor: NSColor {
        switch self {
        case .spelling: .systemRed
        case .grammar: .systemOrange
        case .punctuation: .systemYellow
        case .style: .systemBlue
        }
    }
    var symbol: String {
        switch self {
        case .spelling: "textformat.abc"
        case .grammar: "text.badge.checkmark"
        case .punctuation: "ellipsis.curlybraces"
        case .style: "wand.and.stars"
        }
    }
}

struct EditorView: View {
    @ObservedObject var model = EditorModel.shared
    @ObservedObject var ai = AIEngine.shared

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                toolbar
                Divider()
                ZStack(alignment: .topLeading) {
                    WritingTextView(model: model)
                    if model.text.isEmpty {
                        Text("Start writing, or paste text to check…")
                            .font(.system(size: 16))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 29)
                            .padding(.vertical, 24)
                            .allowsHitTesting(false)
                    }
                }
                Divider()
                statusBar
            }
            .frame(minWidth: 460)

            SuggestionsSidebar(model: model)
                .frame(minWidth: 280, idealWidth: 310, maxWidth: 380)
        }
        .frame(minWidth: 780, minHeight: 520)
        .onAppear { model.scheduleCheck(delay: .zero) }
        .sheet(item: $model.aiResult) { result in
            AIResultSheet(result: result, model: model)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            // Full labels when they fit; icons only (with tooltips) in a narrow window.
            ViewThatFits(in: .horizontal) {
                toolbarButtons(showTitles: true)
                toolbarButtons(showTitles: false)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .bottomLeading) {
            if let error = model.aiError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .offset(y: 14)
                    .onTapGesture { model.aiError = nil }
            }
        }
    }

    private func toolbarButtons(showTitles: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(RewriteMode.allCases) { mode in
                Button {
                    model.runAI(mode)
                } label: {
                    HStack(spacing: 5) {
                        if model.aiBusyMode == mode {
                            ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                        } else {
                            Image(systemName: mode.symbol)
                        }
                        if showTitles { Text(mode.title).lineLimit(1) }
                    }
                    .fixedSize()
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(model.aiBusyMode != nil || !AppSettings.shared.aiEnabled)
                .help(model.selectedRange.length > 0 ? "\(mode.title) the selected text" : "\(mode.title) the whole text")
            }
        }
        .fixedSize()
    }

    private var statusBar: some View {
        HStack(spacing: 14) {
            Label("\(model.wordCount) words", systemImage: "text.word.spacing")
            Text("\(model.characterCount) characters")
            Text("\(model.readingTime) read")
            Spacer()
            if model.isChecking { ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12) }
            Text(model.engine.isEmpty ? "" : model.engine).lineLimit(1).layoutPriority(-1)
            Text("AI: \(ai.backendDescription)").lineLimit(1).truncationMode(.middle)
        }
        .lineLimit(1)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}

// MARK: - Sidebar

private struct SuggestionsSidebar: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if model.visibleIssues.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.visibleIssues) { issue in
                                IssueCard(issue: issue, model: model, expanded: issue.id == model.selectedIssueID)
                                    .id(issue.id)
                                    .onTapGesture { model.selectedIssueID = issue.id }
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: model.selectedIssueID) { _, id in
                        if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                ScoreRing(score: model.score)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Writing score").font(.system(size: 13, weight: .semibold))
                    Text(model.visibleIssues.isEmpty ? "No suggestions" : "\(model.visibleIssues.count) suggestion\(model.visibleIssues.count == 1 ? "" : "s")")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.visibleIssues.contains(where: { !$0.replacements.isEmpty }) {
                    Button("Accept all") { model.acceptAll() }
                        .controlSize(.small)
                }
            }
            ViewThatFits(in: .horizontal) {
                categoryChips(showTitles: true)
                categoryChips(showTitles: false)
            }
        }
        .padding(14)
    }

    private func categoryChips(showTitles: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(IssueCategory.allCases, id: \.self) { category in
                let count = model.count(of: category)
                HStack(spacing: 4) {
                    Circle().fill(category.color).frame(width: 7, height: 7)
                    Text(showTitles ? "\(category.title) \(count)" : "\(count)").lineLimit(1)
                }
                .font(.system(size: 10.5))
                .foregroundStyle(count == 0 ? .tertiary : .secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.05), in: Capsule())
                .help(category.title)
                .fixedSize()
            }
        }
        .fixedSize()
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: model.text.isEmpty ? "pencil.and.outline" : "checkmark.seal.fill")
                .font(.system(size: 34))
                .foregroundStyle(model.text.isEmpty ? Color.secondary : Color.green)
            Text(model.text.isEmpty ? "Your suggestions will appear here" : (model.isChecking ? "Checking…" : "Looking good!"))
                .font(.system(size: 13, weight: .medium))
            if !model.text.isEmpty && !model.isChecking {
                Text("Try Improve or Professional above for a polished rewrite.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

private struct ScoreRing: View {
    let score: Int
    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: 4)
            Circle()
                .trim(from: 0, to: CGFloat(score) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(score)").font(.system(size: 13, weight: .bold, design: .rounded))
        }
        .frame(width: 40, height: 40)
        .animation(.easeOut, value: score)
    }
    private var color: Color { score >= 85 ? .green : score >= 60 ? .orange : .red }
}

private struct IssueCard: View {
    let issue: Issue
    @ObservedObject var model: EditorModel
    let expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(issue.category.color).frame(width: 8, height: 8)
                Text(issue.shortMessage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            HStack(spacing: 6) {
                Text(issue.original)
                    .strikethrough(!issue.replacements.isEmpty, color: issue.category.color)
                    .foregroundStyle(issue.replacements.isEmpty ? .primary : .secondary)
                if let first = issue.replacements.first {
                    Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                    Text(first.isEmpty ? "(remove)" : first).fontWeight(.semibold)
                }
            }
            .font(.system(size: 13))
            .lineLimit(2)

            if expanded {
                Text(issue.message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !issue.replacements.isEmpty {
                    FlowButtons(options: issue.replacements) { option in
                        model.apply(issue, replacement: option)
                    }
                }
                HStack(spacing: 12) {
                    Button("Dismiss") { model.ignore(issue) }
                    if issue.category == .spelling {
                        Button("Add to dictionary") { model.addToDictionary(issue) }
                    } else {
                        Button("Turn off this rule") { model.disableRule(issue) }
                    }
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(expanded ? 0.12 : 0.04), radius: expanded ? 6 : 2, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(expanded ? issue.category.color.opacity(0.6) : Color.primary.opacity(0.06), lineWidth: 1)
        )
        .contentShape(Rectangle())
    }
}

private struct FlowButtons: View {
    let options: [String]
    let action: (String) -> Void
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(options.prefix(3).enumerated()), id: \.offset) { index, option in
                Button(option.isEmpty ? "Remove" : option) { action(option) }
                    .buttonStyle(.borderedProminent)
                    .tint(index == 0 ? .accentColor : .gray)
                    .controlSize(.small)
                    .lineLimit(1)
            }
        }
    }
}

struct AIResultSheet: View {
    let result: EditorModel.AIResult
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(result.mode.title, systemImage: result.mode.symbol)
                .font(.system(size: 15, weight: .semibold))
            VStack(alignment: .leading, spacing: 6) {
                Text("ORIGINAL").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                FittingScrollText(text: result.original.trimmingCharacters(in: .whitespacesAndNewlines), maxHeight: 120)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("SUGGESTED").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                FittingScrollText(text: result.rewritten.trimmingCharacters(in: .whitespacesAndNewlines), maxHeight: 260)
                    .padding(10)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button("Cancel") { model.aiResult = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Copy") { model.copyAIResult() }
                Button("Replace") { model.acceptAIResult() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .font(.system(size: 13))
        .padding(20)
        .frame(width: 520)
    }
}

// MARK: - Text view

struct WritingTextView: NSViewRepresentable {
    @ObservedObject var model: EditorModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = .systemFont(ofSize: 16)
        textView.textContainerInset = NSSize(width: 24, height: 24)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.string = model.text
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes[.paragraphStyle] = paragraph
        textView.textStorage?.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: textView.string.utf16.count))
        context.coordinator.textView = textView
        model.replaceHandler = { [weak textView] range, replacement in
            guard let textView else { return }
            textView.insertText(replacement, replacementRange: range)
        }
        context.coordinator.observe()
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != model.text {
            context.coordinator.isUpdating = true
            textView.string = model.text
            context.coordinator.isUpdating = false
        }
        context.coordinator.drawUnderlines()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: EditorModel
        weak var textView: NSTextView?
        var isUpdating = false
        private var cancellables = Set<AnyCancellable>()

        init(model: EditorModel) { self.model = model }

        func observe() {
            model.$issues.receive(on: RunLoop.main).sink { [weak self] _ in
                DispatchQueue.main.async { self?.drawUnderlines() }
            }.store(in: &cancellables)
            model.$selectedIssueID.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] id in
                DispatchQueue.main.async {
                    self?.drawUnderlines()
                    self?.reveal(issueID: id)
                }
            }.store(in: &cancellables)
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
            model.textWillChange(in: range, replacementLength: (replacementString ?? "").utf16.count)
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdating, let textView else { return }
            model.text = textView.string
            drawUnderlines()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            let range = textView.selectedRange()
            model.selectedRange = range
            if range.length == 0,
               let hit = model.visibleIssues.first(where: { range.location >= $0.location && range.location <= $0.end }) {
                if model.selectedIssueID != hit.id { model.selectedIssueID = hit.id }
            }
        }

        func drawUnderlines() {
            guard let textView, let layoutManager = textView.layoutManager else { return }
            let full = NSRange(location: 0, length: (textView.string as NSString).length)
            layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: full)
            layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: full)
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
            for issue in model.visibleIssues where NSMaxRange(issue.range) <= full.length {
                let style = NSUnderlineStyle.thick.rawValue
                layoutManager.addTemporaryAttributes([
                    .underlineStyle: style,
                    .underlineColor: issue.category.nsColor.withAlphaComponent(0.85)
                ], forCharacterRange: issue.range)
                if issue.id == model.selectedIssueID {
                    layoutManager.addTemporaryAttribute(.backgroundColor, value: issue.category.nsColor.withAlphaComponent(0.18), forCharacterRange: issue.range)
                }
            }
        }

        private func reveal(issueID: String?) {
            guard let issueID, let textView,
                  let issue = model.visibleIssues.first(where: { $0.id == issueID }),
                  NSMaxRange(issue.range) <= (textView.string as NSString).length else { return }
            textView.scrollRangeToVisible(issue.range)
        }
    }
}


/// Text that takes exactly the height it needs, and only scrolls once it would
/// exceed `maxHeight`. (A bare ScrollView has no height of its own, so in a sheet
/// it collapsed to a sliver and hid the suggestion.)
struct FittingScrollText: View {
    let text: String
    let maxHeight: CGFloat
    @LocalState private var contentHeight: CGFloat = 18

    private struct HeightKey: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }

    var body: some View {
        ScrollView {
            Text(text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: HeightKey.self, value: proxy.size.height)
                })
        }
        .scrollIndicators(contentHeight > maxHeight ? .automatic : .never)
        .frame(height: min(max(contentHeight, 16), maxHeight))
        .onPreferenceChange(HeightKey.self) { if $0 > 0 { contentHeight = $0 } }
    }
}
