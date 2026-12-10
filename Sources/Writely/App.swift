import AppKit
import Combine
import SwiftUI

@main
enum WritelyMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    static weak var shared: AppDelegate?

    private var statusItem: NSStatusItem!
    private var editorWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var terminationSource: DispatchSourceSignal?

    override init() {
        super.init()
        AppDelegate.shared = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count {
            renderSnapshot(to: CommandLine.arguments[index + 1])
            return
        }
        if !Self.ensureSingleInstance() { NSApp.terminate(nil); return }
        // `kill`/logout send SIGTERM, which skips applicationWillTerminate and would
        // leave the Java and llama processes running. Route it through a normal quit.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSource = source
        setUpMainMenu()
        setUpStatusItem()

        LanguageToolServer.shared.warmUp()
        AIEngine.shared.warmUp()
        LocalAPIServer.shared.start()

        let settings = AppSettings.shared
        if settings.liveChecking {
            if AXIsProcessTrusted() {
                LiveMonitor.shared.start()
            }
        }
        settings.$liveChecking.dropFirst().sink { enabled in
            Task { @MainActor in
                if enabled {
                    if AXIsProcessTrusted() { LiveMonitor.shared.start() } else { LiveMonitor.shared.requestAccessibility() }
                } else {
                    LiveMonitor.shared.stop()
                }
            }
        }.store(in: &cancellables)
        settings.$language.dropFirst().sink { _ in Task { @MainActor in Proofreader.shared.invalidateCache() } }.store(in: &cancellables)
        settings.$pickyMode.dropFirst().sink { _ in Task { @MainActor in Proofreader.shared.invalidateCache() } }.store(in: &cancellables)

        // First launch (or permission missing): show the editor so people see what the app does.
        if !UserDefaults.standard.bool(forKey: "hasLaunchedV2") || (settings.liveChecking && !AXIsProcessTrusted()) {
            UserDefaults.standard.set(true, forKey: "hasLaunchedV2")
            showEditor()
            if settings.liveChecking && !AXIsProcessTrusted() { showSettings() }
        }
    }

    /// Developer aid: `Writely --snapshot out.png` renders the editor with sample text to a PNG
    /// (a window can draw itself without Screen Recording permission).
    private func renderSnapshot(to path: String) {
        let model = EditorModel.shared
        model.text = "i has went to the store yesterday and buyed a apple. Their going to recieve the package tommorow, but i dont know when it arrive.\n\nWe should of left earlier, irregardless of the weather."
        let env = ProcessInfo.processInfo.environment
        let width = CGFloat(Double(env["WRITELY_SNAPSHOT_WIDTH"] ?? "") ?? 1040)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        if env["WRITELY_SNAPSHOT_SHEET"] == "1" {
            let original = "Let's examine how it is functioning and performing."
            let result = EditorModel.AIResult(mode: .friendly, range: NSRange(location: 0, length: (original as NSString).length),
                                              original: original, rewritten: "Let's take a look at how it's working and performing!")
            let host = NSHostingController(rootView: AIResultSheet(result: result, model: model))
            window.contentViewController = host
            window.setContentSize(host.view.fittingSize)
        } else {
            window.contentViewController = NSHostingController(rootView: EditorView())
            window.setContentSize(NSSize(width: width, height: 640))
        }
        window.orderBack(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
            if let first = model.visibleIssues.first { model.selectedIssueID = first.id }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let view = window.contentView?.superview ?? window.contentView, let layer = view.layer,
                      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0),
                      let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
                context.cgContext.scaleBy(x: 2, y: 2)
                layer.render(in: context.cgContext)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                LanguageToolServer.shared.stop()
                exit(0)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        LiveMonitor.shared.stop()
        LanguageToolServer.shared.stop()
        AIEngine.shared.stop()
        LocalAPIServer.shared.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showEditor()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quit if another Writely is already running (avoids two JVMs and port clashes).
    private static func ensureSingleInstance() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return true }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if let other = others.first {
            other.activate()
            return false
        }
        return true
    }

    // MARK: - Menus

    private func setUpMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Writely", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettingsAction), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Writely", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Writely", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "pencil.line", accessibilityDescription: "Writely")
            image?.isTemplate = true
            button.image = image
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let monitor = LiveMonitor.shared
        let settings = AppSettings.shared

        let statusLine = NSMenuItem(title: monitor.isRunning ? monitor.status : (settings.liveChecking ? monitor.status : "Live checking is off"), action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let live = NSMenuItem(title: "Live checking in other apps", action: #selector(toggleLive), keyEquivalent: "")
        live.state = settings.liveChecking ? .on : .off
        live.target = self
        menu.addItem(live)

        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let bundleID = app.bundleIdentifier {
            let disabled = settings.isAppDisabled(bundleID)
            let item = NSMenuItem(title: disabled ? "Resume in \(app.localizedName ?? bundleID)" : "Pause in \(app.localizedName ?? bundleID)",
                                  action: #selector(toggleFrontApp(_:)), keyEquivalent: "")
            item.representedObject = bundleID
            item.target = self
            menu.addItem(item)
        }
        if settings.liveChecking && !monitor.accessibilityGranted {
            let grant = NSMenuItem(title: "Allow \(AX.permissionName) Access…", action: #selector(grantAccess), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
        }
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Writely Editor", action: #selector(showEditorAction), keyEquivalent: "e")
        open.target = self
        menu.addItem(open)
        let prefs = NSMenuItem(title: "Settings…", action: #selector(showSettingsAction), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        menu.addItem(.separator())
        let ai = NSMenuItem(title: "AI: \(AIEngine.shared.backendDescription)", action: nil, keyEquivalent: "")
        ai.isEnabled = false
        menu.addItem(ai)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Writely", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func toggleLive() { AppSettings.shared.liveChecking.toggle() }
    @objc private func grantAccess() { LiveMonitor.shared.requestAccessibility() }
    @objc private func toggleFrontApp(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        let settings = AppSettings.shared
        settings.setApp(bundleID, disabled: !settings.isAppDisabled(bundleID))
    }
    @objc private func showEditorAction() { showEditor() }
    @objc private func showSettingsAction() { showSettings() }

    // MARK: - Windows

    func showEditor() {
        if editorWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1040, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false
            )
            window.title = "Writely"
            window.titlebarAppearsTransparent = false
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: EditorView())
            window.setFrameAutosaveName("WritelyEditor")
            if !window.setFrameUsingName("WritelyEditor") { window.center() }
            window.delegate = self
            editorWindow = window
        }
        present(editorWindow!)
    }

    func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                styleMask: [.titled, .closable],
                backing: .buffered, defer: false
            )
            window.title = "Writely Settings"
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: SettingsView())
            window.center()
            window.delegate = self
            settingsWindow = window
        }
        present(settingsWindow!)
    }

    private func present(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        // Go back to a menu-bar-only app once no windows are open.
        DispatchQueue.main.async {
            let anyVisible = [self.editorWindow, self.settingsWindow].contains { $0?.isVisible == true }
            if !anyVisible { NSApp.setActivationPolicy(.accessory) }
        }
    }
}
