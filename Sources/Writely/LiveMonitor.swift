import AppKit
import ApplicationServices
import Combine

/// An issue found in another app's text field, plus where it is on screen.
struct LiveMark: Identifiable {
    var issue: Issue
    var rect: CGRect?
    var id: String { issue.id }
}

/// What the floating popup is showing.
enum LivePopup: Equatable {
    case none
    case issue(String)          // hover card for one issue (by id)
    case panel                  // list of issues + AI actions, opened from the badge
    case aiWorking(RewriteMode)
    case aiResult(LiveAIResult)
    case message(String)
}

struct LiveAIResult: Equatable {
    let mode: RewriteMode
    let range: NSRange
    let original: String
    let rewritten: String
}

/// Watches the focused text field in the frontmost app through Accessibility,
/// checks it after a typing pause and drives the on-screen overlay.
@MainActor
final class LiveMonitor: ObservableObject {
    static let shared = LiveMonitor()

    @Published private(set) var isRunning = false
    @Published private(set) var accessibilityGranted = AXIsProcessTrusted()
    @Published private(set) var status = "Off"
    @Published private(set) var marks: [LiveMark] = []
    @Published private(set) var fieldFrame: CGRect?
    @Published private(set) var targetAppName = ""
    @Published private(set) var isChecking = false
    @Published var popup: LivePopup = .none

    private(set) var target: AXUIElement?
    private var targetPID: pid_t?
    private var targetBundleID: String?
    private var lastText: String?
    private var lastCheckedText: String?
    private var ignoredKeys = Set<String>()
    private var checkTask: Task<Void, Never>?
    private var aiTask: Task<Void, Never>?
    private var pollTimer: Timer?
    private var permissionTimer: Timer?
    private var workspaceObserver: NSObjectProtocol?
    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var pollScheduled = false
    private var tick = 0
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private lazy var overlay = OverlayController(monitor: self)

    private static let browsers: Set<String> = [
        "com.google.chrome", "com.google.chrome.canary", "com.google.chrome.beta", "com.google.chrome.dev",
        "org.chromium.chromium", "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.browser",
        "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.apple.safari", "org.mozilla.firefox"
    ]

    private init() {
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermission() }
        }
    }

    var visibleMarks: [LiveMark] { marks.filter { !ignoredKeys.contains($0.issue.ignoreKey) } }

    var fieldHasSelection: Bool {
        guard let target, let range = AX.selectedRange(target) else { return false }
        return range.length > 0
    }

    // MARK: - Lifecycle

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        accessibilityGranted = AXIsProcessTrustedWithOptions(options)
        if !accessibilityGranted {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    private func refreshPermission() {
        let granted = AXIsProcessTrusted()
        if granted != accessibilityGranted { accessibilityGranted = granted }
        if granted && AppSettings.shared.liveChecking && !isRunning {
            start()
        } else if !granted && isRunning {
            stop()
            status = "Needs \(AX.permissionName) permission"
        } else if !granted && AppSettings.shared.liveChecking {
            status = "Needs \(AX.permissionName) permission"
        }
    }

    func start() {
        guard !isRunning else { return }
        guard AXIsProcessTrusted() else {
            status = "Needs \(AX.permissionName) permission"
            return
        }
        isRunning = true
        status = "Watching for text fields"
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        poll()
    }

    func stop() {
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }
        workspaceObserver = nil
        detachObserver()
        clearTarget()
        status = "Off"
    }

    // MARK: - Polling

    /// Called on a timer and whenever the target app posts an AX notification.
    func poll() {
        pollScheduled = false
        guard isRunning else { return }
        tick += 1
        guard let app = NSWorkspace.shared.frontmostApplication else { return clearTarget() }
        let pid = app.processIdentifier
        if pid == ownPID { return } // our own popup or window is in front; keep state as is

        let bundleID = app.bundleIdentifier ?? ""
        targetAppName = app.localizedName ?? "this app"
        if AppSettings.shared.isAppDisabled(bundleID) {
            status = "Paused in \(targetAppName)"
            return clearTarget()
        }
        if Self.browsers.contains(bundleID.lowercased()),
           LocalAPIServer.shared.extensionRecentlyActive || !AppSettings.shared.checkInBrowsers {
            status = LocalAPIServer.shared.extensionRecentlyActive ? "Browser handled by the Writely extension" : "Paused in browsers"
            return clearTarget()
        }

        attachObserver(to: pid, bundleID: bundleID)

        guard let focused = AX.focusedElement(ofApp: pid) else {
            status = "Watching \(targetAppName)"
            return clearTarget()
        }
        if let target, CFEqual(target, focused) {
            // Same field: look for edits, and keep marks glued to the text while it scrolls.
            guard let text = AX.value(focused) else { return clearTarget() }
            if text != lastText {
                textChanged(to: text)
            } else if !visibleMarks.isEmpty || fieldFrame != nil {
                refreshGeometry()
            }
            return
        }

        clearTarget()
        guard AX.isWritableTextField(focused), let text = AX.value(focused), (text as NSString).length <= 100_000 else {
            status = "Watching \(targetAppName)"
            return
        }
        target = focused
        targetPID = pid
        targetBundleID = bundleID
        status = "Checking in \(targetAppName)"
        textChanged(to: text)
    }

    private func schedulePoll() {
        guard !pollScheduled else { return }
        pollScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.poll() }
    }

    private func clearTarget() {
        checkTask?.cancel()
        aiTask?.cancel()
        target = nil
        targetPID = nil
        lastText = nil
        lastCheckedText = nil
        marks = []
        fieldFrame = nil
        isChecking = false
        if popup != .none { popup = .none }
        overlay.hideAll()
    }

    private func textChanged(to text: String) {
        let old = lastText
        lastText = text
        // Shift existing marks through the edit so they don't jump or blink while typing.
        if let old, let changed = TextUtil.changedRange(from: old, to: text) {
            let delta = (text as NSString).length - (old as NSString).length
            marks = marks.compactMap { mark in
                if mark.issue.end <= changed.location { return mark }
                if mark.issue.location >= NSMaxRange(changed) { return LiveMark(issue: mark.issue.shifted(by: delta), rect: nil) }
                return nil
            }
        }
        if case .issue = popup { popup = .none }
        refreshGeometry()
        scheduleCheck()
    }

    private func scheduleCheck() {
        checkTask?.cancel()
        guard let target, let text = lastText else { return }
        checkTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self else { return }
            await self.check(text: text, element: target)
        }
    }

    private func check(text: String, element: AXUIElement) async {
        let ns = text as NSString
        let words = TextUtil.wordCount(text)
        let minimumWords = AX.isSingleLine(element) ? 4 : 2
        guard words >= minimumWords else {
            marks = []
            lastCheckedText = text
            refreshGeometry()
            return
        }
        let caret = AX.selectedRange(element)?.location ?? ns.length
        let window = TextUtil.checkWindow(in: ns, around: caret, limit: 6_000)
        let slice = ns.substring(with: window)
        isChecking = true
        let found = await Proofreader.shared.check(slice)
        isChecking = false
        guard !Task.isCancelled, let target, CFEqual(target, element), lastText == text else { return }
        marks = found.map { LiveMark(issue: $0.shifted(by: window.location), rect: nil) }
        lastCheckedText = text
        let count = visibleMarks.count
        status = count == 0 ? "No issues in \(targetAppName)" : "\(count) suggestion\(count == 1 ? "" : "s") in \(targetAppName)"
        refreshGeometry()
    }

    /// Re-measure every mark and the field, then redraw the overlay.
    func refreshGeometry() {
        guard let target else { return overlay.hideAll() }
        let frame = AX.frame(of: target)
        fieldFrame = frame
        let visibleArea = frame?.insetBy(dx: -2, dy: -2)
        for index in marks.indices {
            var rect = AX.bounds(of: marks[index].issue.range, in: target)
            if let r = rect, let visibleArea, !visibleArea.intersects(r) { rect = nil } // scrolled out of view
            if let r = rect, r.width > 2000 || r.height > 200 { rect = nil }          // bogus multi-line union
            marks[index].rect = rect
        }
        let showBadge = (lastText.map(TextUtil.wordCount) ?? 0) >= 3
        overlay.update(marks: visibleMarks, fieldFrame: frame, showBadge: showBadge, checking: isChecking)
    }

    // MARK: - Actions (called from the overlay)

    func apply(_ mark: LiveMark, replacement: String) {
        guard let target else { return }
        popup = .none
        if AX.replace(range: mark.issue.range, in: target, expectedOriginal: mark.issue.original, with: replacement) {
            marks.removeAll { $0.id == mark.id }
            schedulePoll()
        } else {
            popup = .message("\(targetAppName) didn't accept the change. The text may have changed — try again.")
            scheduleCheck()
        }
    }

    func applyAll() {
        // Back to front so earlier ranges stay valid.
        for mark in visibleMarks.filter({ !$0.issue.replacements.isEmpty }).sorted(by: { $0.issue.location > $1.issue.location }) {
            guard let target, let replacement = mark.issue.replacements.first else { continue }
            _ = AX.replace(range: mark.issue.range, in: target, expectedOriginal: mark.issue.original, with: replacement)
        }
        marks = []
        popup = .none
        schedulePoll()
    }

    func ignore(_ mark: LiveMark) {
        ignoredKeys.insert(mark.issue.ignoreKey)
        popup = .none
        refreshGeometry()
    }

    func addToDictionary(_ mark: LiveMark) {
        UserDictionary.shared.add(mark.issue.original)
        Proofreader.shared.invalidateCache()
        marks.removeAll { $0.issue.category == .spelling && $0.issue.original.lowercased() == mark.issue.original.lowercased() }
        popup = .none
        refreshGeometry()
    }

    func disableApp() {
        if let targetBundleID { AppSettings.shared.setApp(targetBundleID, disabled: true) }
        clearTarget()
    }

    /// Rewrite the selection, or the paragraph around the caret, with the AI.
    func runAI(_ mode: RewriteMode) {
        guard let target, let text = AX.value(target) else { return }
        let ns = text as NSString
        var range = AX.selectedRange(target) ?? NSRange(location: ns.length, length: 0)
        if range.length == 0 || NSMaxRange(range) > ns.length {
            range = TextUtil.paragraphRange(in: ns, around: min(range.location, ns.length))
            // Exclude the trailing newline from the paragraph.
            while range.length > 0, let scalar = UnicodeScalar(ns.character(at: NSMaxRange(range) - 1)),
                  CharacterSet.newlines.contains(scalar) { range.length -= 1 }
            if range.length == 0 { range = NSRange(location: 0, length: ns.length) }
        }
        let original = ns.substring(with: range)
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        popup = .aiWorking(mode)
        aiTask?.cancel()
        aiTask = Task { [weak self] in
            do {
                let rewritten = try await AIEngine.shared.rewrite(original, mode: mode)
                guard !Task.isCancelled, let self else { return }
                let full = AIEngine.preservingEdges(of: original, rewritten)
                self.popup = full == original
                    ? .message("Looks good — nothing to change.")
                    : .aiResult(LiveAIResult(mode: mode, range: range, original: original, rewritten: full))
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.popup = .message(error.localizedDescription)
            }
        }
    }

    func acceptAI(_ result: LiveAIResult) {
        guard let target else { return }
        popup = .none
        if !AX.replace(range: result.range, in: target, expectedOriginal: result.original, with: result.rewritten) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(result.rewritten, forType: .string)
            popup = .message("Couldn't insert it here, so the rewrite was copied. Paste it with ⌘V.")
        }
        schedulePoll()
    }

    // MARK: - AX notifications

    private func attachObserver(to pid: pid_t, bundleID: String) {
        guard observedPID != pid else { return }
        detachObserver()
        let app = AXUIElementCreateApplication(pid)
        // Electron and Chromium only build their accessibility tree when asked.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var newObserver: AXObserver?
        guard AXObserverCreate(pid, liveMonitorCallback, &newObserver) == .success, let newObserver else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXFocusedUIElementChangedNotification, kAXValueChangedNotification, kAXSelectedTextChangedNotification,
                     kAXWindowMovedNotification, kAXWindowResizedNotification, kAXFocusedWindowChangedNotification] {
            AXObserverAddNotification(newObserver, app, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .defaultMode)
        observer = newObserver
        observedPID = pid
    }

    private func detachObserver() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        observedPID = nil
    }

    fileprivate func handleNotification(_ name: String) {
        if name == kAXWindowMovedNotification as String || name == kAXWindowResizedNotification as String {
            refreshGeometry()
        } else {
            schedulePoll()
        }
    }
}

private func liveMonitorCallback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let monitor = Unmanaged<LiveMonitor>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    MainActor.assumeIsolated { monitor.handleNotification(name) }
}
