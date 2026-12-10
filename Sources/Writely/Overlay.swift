import AppKit
import Combine
import SwiftUI

/// Panels that never steal focus from the app being typed in.
private final class OverlayPanel: NSPanel {
    init(clickThrough: Bool) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = clickThrough
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on a button act immediately, even though the panel isn't key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class OverlayController {
    private unowned let monitor: LiveMonitor
    private let underlinePanel = OverlayPanel(clickThrough: true)
    private let underlineView = UnderlineView()
    private let badgePanel = OverlayPanel(clickThrough: false)
    private let popupPanel = OverlayPanel(clickThrough: false)
    private var popupHost: FirstMouseHostingView<LivePopupView>!
    private var badgeHost: FirstMouseHostingView<BadgeView>!
    private var hoverTimer: Timer?
    private var hoverCandidate: (id: String, since: Date)?
    private var leftPopupAt: Date?
    private var clickMonitor: Any?
    private var cancellables = Set<AnyCancellable>()
    private var marks: [LiveMark] = []

    init(monitor: LiveMonitor) {
        self.monitor = monitor
        underlinePanel.contentView = underlineView

        badgeHost = FirstMouseHostingView(rootView: BadgeView(monitor: monitor))
        badgePanel.contentView = badgeHost
        badgePanel.setContentSize(NSSize(width: 30, height: 30))

        popupHost = FirstMouseHostingView(rootView: LivePopupView(monitor: monitor))
        popupHost.sizingOptions = [.intrinsicContentSize]
        popupPanel.contentView = popupHost
        popupPanel.hasShadow = false

        monitor.$popup.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] popup in
            DispatchQueue.main.async { self?.popupChanged(popup) }
        }.store(in: &cancellables)
    }

    func update(marks: [LiveMark], fieldFrame: CGRect?, showBadge: Bool, checking: Bool) {
        self.marks = marks
        drawUnderlines(marks.compactMap { mark in mark.rect.map { ($0, mark.issue.category) } })
        placeBadge(fieldFrame: fieldFrame, visible: showBadge && fieldFrame != nil)
        ensureTimers(active: !marks.isEmpty || monitor.popup != .none)
        if monitor.popup != .none { positionPopup() }
    }

    func hideAll() {
        underlinePanel.orderOut(nil)
        badgePanel.orderOut(nil)
        popupPanel.orderOut(nil)
        marks = []
        hoverCandidate = nil
        ensureTimers(active: false)
    }

    // MARK: - Underlines

    private func drawUnderlines(_ items: [(CGRect, IssueCategory)]) {
        guard !items.isEmpty else { underlinePanel.orderOut(nil); return }
        let union = items.map(\.0).reduce(items[0].0) { $0.union($1) }.insetBy(dx: -3, dy: -4)
        underlinePanel.setFrame(union, display: false)
        underlineView.frame = NSRect(origin: .zero, size: union.size)
        underlineView.items = items.map { ($0.0.offsetBy(dx: -union.minX, dy: -union.minY), $0.1) }
        underlinePanel.orderFrontRegardless()
    }

    // MARK: - Badge

    private func placeBadge(fieldFrame: CGRect?, visible: Bool) {
        guard visible, let field = fieldFrame else { badgePanel.orderOut(nil); return }
        let size: CGFloat = 26
        // Inside the bottom-right corner of the field, like a floating action button.
        let inset: CGFloat = field.height > 60 ? 8 : max(2, (field.height - size) / 2)
        var origin = CGPoint(x: field.maxX - size - inset, y: field.minY + inset)
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(field) }) {
            origin.x = min(max(origin.x, screen.visibleFrame.minX), screen.visibleFrame.maxX - size)
            origin.y = min(max(origin.y, screen.visibleFrame.minY), screen.visibleFrame.maxY - size)
        }
        badgePanel.setFrame(NSRect(origin: origin, size: NSSize(width: size, height: size)), display: true)
        badgePanel.orderFrontRegardless()
    }

    // MARK: - Popup

    private func popupChanged(_ popup: LivePopup) {
        if popup == .none {
            popupPanel.orderOut(nil)
            removeClickMonitor()
        } else {
            positionPopup()
            popupPanel.orderFrontRegardless()
            installClickMonitor()
            ensureTimers(active: true)
        }
    }

    private func positionPopup() {
        popupHost.layoutSubtreeIfNeeded()
        let size = popupHost.fittingSize
        guard size.width > 4, size.height > 4 else { return }
        let anchor: CGRect
        var preferAbove = true
        if case .issue(let id) = monitor.popup, let rect = marks.first(where: { $0.id == id })?.rect {
            anchor = rect
        } else if badgePanel.isVisible {
            anchor = badgePanel.frame
            preferAbove = false
        } else if let field = monitor.fieldFrame {
            anchor = CGRect(x: field.maxX - 30, y: field.minY, width: 30, height: 30)
        } else {
            anchor = CGRect(origin: NSEvent.mouseLocation, size: .zero)
        }
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor.insetBy(dx: -1, dy: -1)) }) ?? NSScreen.main
        let visible = screen?.visibleFrame.insetBy(dx: 8, dy: 8) ?? .infinite

        var x: CGFloat
        if case .issue = monitor.popup {
            x = anchor.minX - 12
        } else {
            x = anchor.maxX - size.width
        }
        x = min(max(x, visible.minX), visible.maxX - size.width)

        let above = anchor.maxY + 6
        let below = anchor.minY - size.height - 6
        var y: CGFloat
        if preferAbove {
            y = above + size.height <= visible.maxY ? above : below
        } else {
            y = below >= visible.minY ? below : above
        }
        y = min(max(y, visible.minY), visible.maxY - size.height)
        popupPanel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            Task { @MainActor in
                guard let self else { return }
                if event.type == .keyDown {
                    if event.keyCode == 53 { self.monitor.popup = .none } // Esc
                    return
                }
                let point = NSEvent.mouseLocation
                if !self.popupPanel.frame.contains(point) && !self.badgePanel.frame.contains(point) {
                    if case .aiWorking = self.monitor.popup { return }
                    self.monitor.popup = .none
                }
            }
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    // MARK: - Hover

    private func ensureTimers(active: Bool) {
        if active, hoverTimer == nil {
            let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.trackHover() }
            }
            RunLoop.main.add(timer, forMode: .common)
            hoverTimer = timer
        } else if !active {
            hoverTimer?.invalidate()
            hoverTimer = nil
        }
    }

    private func trackHover() {
        let point = NSEvent.mouseLocation
        let overPopup = popupPanel.isVisible && popupPanel.frame.insetBy(dx: -6, dy: -6).contains(point)
        let hit = marks.first { $0.rect?.insetBy(dx: -2, dy: -4).contains(point) == true }

        switch monitor.popup {
        case .issue(let id):
            if overPopup || hit?.id == id {
                leftPopupAt = nil
            } else if let hit {
                monitor.popup = .issue(hit.id)
            } else {
                if leftPopupAt == nil { leftPopupAt = Date() }
                if Date().timeIntervalSince(leftPopupAt!) > 0.45 {
                    monitor.popup = .none
                    leftPopupAt = nil
                }
            }
        case .none:
            guard let hit else { hoverCandidate = nil; return }
            if hoverCandidate?.id != hit.id {
                hoverCandidate = (hit.id, Date())
            } else if let since = hoverCandidate?.since, Date().timeIntervalSince(since) > 0.18 {
                monitor.popup = .issue(hit.id)
                hoverCandidate = nil
                leftPopupAt = nil
            }
        default:
            break // panels opened by click stay until dismissed
        }
        if marks.isEmpty && monitor.popup == .none { ensureTimers(active: false) }
    }
}

// MARK: - Views

private final class UnderlineView: NSView {
    var items: [(CGRect, IssueCategory)] = [] { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        for (rect, category) in items {
            let path = NSBezierPath()
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            let baseline = rect.minY + 1.5
            let amplitude: CGFloat = 1.3, wavelength: CGFloat = 4
            var x = rect.minX
            path.move(to: NSPoint(x: x, y: baseline))
            var up = true
            while x < rect.maxX {
                let next = min(x + wavelength / 2, rect.maxX)
                path.curve(to: NSPoint(x: next, y: baseline),
                           controlPoint1: NSPoint(x: x + (next - x) / 2, y: baseline + (up ? amplitude : -amplitude) * 1.4),
                           controlPoint2: NSPoint(x: x + (next - x) / 2, y: baseline + (up ? amplitude : -amplitude) * 1.4))
                x = next
                up.toggle()
            }
            category.nsColor.setStroke()
            path.stroke()
        }
    }
}

private struct BadgeView: View {
    @ObservedObject var monitor: LiveMonitor

    var body: some View {
        let count = monitor.visibleMarks.count
        Button {
            monitor.popup = monitor.popup == .panel ? .none : .panel
        } label: {
            ZStack {
                Circle()
                    .fill(count == 0 ? Color.green : (monitor.visibleMarks.contains { $0.issue.category == .spelling || $0.issue.category == .grammar } ? Color.red : Color.orange))
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                if monitor.isChecking && count == 0 {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if count == 0 {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                } else {
                    Text(count > 99 ? "99+" : "\(count)").font(.system(size: count > 9 ? 9.5 : 11.5, weight: .bold, design: .rounded)).foregroundStyle(.white)
                }
            }
            .frame(width: 22, height: 22)
            .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1.5))
            .frame(width: 26, height: 26)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Writely")
    }
}

struct LivePopupView: View {
    @ObservedObject var monitor: LiveMonitor

    var body: some View {
        Group {
            switch monitor.popup {
            case .none:
                EmptyView()
            case .issue(let id):
                if let mark = monitor.visibleMarks.first(where: { $0.id == id }) {
                    IssuePopup(mark: mark, monitor: monitor).frame(width: 300)
                }
            case .panel:
                PanelPopup(monitor: monitor).frame(width: 320)
            case .aiWorking(let mode):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("\(mode.title)…").font(.system(size: 13))
                    Spacer()
                    Button("Cancel") { monitor.popup = .none }.buttonStyle(.link).font(.system(size: 12))
                }
                .padding(14)
                .frame(width: 260)
            case .aiResult(let result):
                AIResultPopup(result: result, monitor: monitor).frame(width: 380)
            case .message(let text):
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(text).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { monitor.popup = .none } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(width: 300)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        )
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
        .padding(12) // room for the shadow inside the transparent panel
        .fixedSize()
    }
}

private struct IssuePopup: View {
    let mark: LiveMark
    let monitor: LiveMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Circle().fill(mark.issue.category.color).frame(width: 8, height: 8)
                Text(mark.issue.shortMessage).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button { monitor.popup = .none } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(.tertiary)
            }
            if mark.issue.replacements.isEmpty {
                Text(mark.issue.original).font(.system(size: 14, weight: .medium))
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(mark.issue.replacements.prefix(3).enumerated()), id: \.offset) { index, option in
                        Button { monitor.apply(mark, replacement: option) } label: {
                            Text(option.isEmpty ? "Remove “\(mark.issue.original)”" : option)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(index == 0 ? Color.white : Color.primary)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(index == 0 ? Color.accentColor : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Text(mark.issue.message).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 14) {
                Button("Dismiss") { monitor.ignore(mark) }
                if mark.issue.category == .spelling {
                    Button("Add to dictionary") { monitor.addToDictionary(mark) }
                }
            }
            .buttonStyle(.link)
            .font(.system(size: 11.5))
        }
        .padding(13)
    }
}

private struct PanelPopup: View {
    @ObservedObject var monitor: LiveMonitor
    @ObservedObject var ai = AIEngine.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Writely").font(.system(size: 13, weight: .bold))
                Spacer()
                let count = monitor.visibleMarks.count
                Text(count == 0 ? "No issues" : "\(count) suggestion\(count == 1 ? "" : "s")")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if !monitor.visibleMarks.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(monitor.visibleMarks.prefix(30)) { mark in
                            HStack(spacing: 8) {
                                Circle().fill(mark.issue.category.color).frame(width: 7, height: 7)
                                Text(mark.issue.original).strikethrough(!mark.issue.replacements.isEmpty).foregroundStyle(.secondary).lineLimit(1)
                                if let first = mark.issue.replacements.first {
                                    Image(systemName: "arrow.right").font(.system(size: 8)).foregroundStyle(.tertiary)
                                    Button(first.isEmpty ? "remove" : first) { monitor.apply(mark, replacement: first) }
                                        .buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Color.accentColor).lineLimit(1)
                                } else {
                                    Text(mark.issue.shortMessage).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Button { monitor.ignore(mark) } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                                    .buttonStyle(.plain).foregroundStyle(.tertiary)
                            }
                            .font(.system(size: 12.5))
                        }
                    }
                }
                .frame(maxHeight: 180)
                if monitor.visibleMarks.contains(where: { !$0.issue.replacements.isEmpty }) {
                    Button { monitor.applyAll() } label: {
                        Label("Accept all suggestions", systemImage: "checkmark.circle.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.regular)
                }
            }
            Divider()
            Text(monitor.fieldHasSelection ? "AI · SELECTED TEXT" : "AI · CURRENT PARAGRAPH")
                .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary)
            if AppSettings.shared.aiEnabled {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(RewriteMode.allCases) { mode in
                        Button { monitor.runAI(mode) } label: {
                            VStack(spacing: 3) {
                                Image(systemName: mode.symbol).font(.system(size: 13))
                                Text(mode.title).font(.system(size: 10.5)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                Text("AI rewriting is turned off in Settings.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack {
                Button("Pause in \(monitor.targetAppName)") { monitor.disableApp() }
                Spacer()
                Button("Open Writely") { AppDelegate.shared?.showEditor() }
            }
            .buttonStyle(.link).font(.system(size: 11))
        }
        .padding(13)
    }
}

private struct AIResultPopup: View {
    let result: LiveAIResult
    let monitor: LiveMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(result.mode.title, systemImage: result.mode.symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            FittingScrollText(text: result.rewritten.trimmingCharacters(in: .whitespacesAndNewlines), maxHeight: 240)
                .font(.system(size: 13.5))
            HStack {
                Button("Dismiss") { monitor.popup = .none }
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.rewritten.trimmingCharacters(in: .whitespacesAndNewlines), forType: .string)
                    monitor.popup = .none
                }
                Button("Replace") { monitor.acceptAI(result) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.regular)
        }
        .padding(14)
    }
}
