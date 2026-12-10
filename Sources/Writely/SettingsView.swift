import AppKit
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralTab().tabItem { Label("General", systemImage: "gearshape") }
            AITab().tabItem { Label("AI", systemImage: "sparkles") }
            AppsTab().tabItem { Label("Apps", systemImage: "square.grid.2x2") }
            DictionaryTab().tabItem { Label("Dictionary", systemImage: "book") }
            BrowserTab().tabItem { Label("Browser", systemImage: "globe") }
        }
        .padding(20)
        .frame(width: 620, height: 520)
    }
}

private struct GeneralTab: View {
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var monitor = LiveMonitor.shared
    @LocalState private var launchAtLogin = AppSettings.shared.launchAtLogin
    @LocalState private var ltInstalled = LanguageToolServer.shared.isInstalled

    var body: some View {
        Form {
            Section {
                Toggle("Check writing live in other apps", isOn: $settings.liveChecking)
                HStack {
                    Circle().fill(monitor.accessibilityGranted ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(monitor.accessibilityGranted ? "\(AX.permissionName) permission granted" : "\(AX.permissionName) permission needed for live checking")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !monitor.accessibilityGranted {
                        Button("Allow Access…") { monitor.requestAccessibility() }
                    }
                }
                .font(.system(size: 12))
                if !monitor.accessibilityGranted {
                    Text("Click Allow Access, then turn on Writely in \(AX.permissionPath). If Writely is already on but this still says “needed”, select it, remove it with “–” and add /Applications/Writely.app again with “+” (macOS ties the permission to each build).")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("Status: \(monitor.status)").font(.system(size: 11)).foregroundStyle(.secondary)
            } header: { Text("Live checking") }

            Section {
                Picker("Language", selection: $settings.language) {
                    Text("English (US)").tag("en-US")
                    Text("English (UK)").tag("en-GB")
                    Text("English (Canada)").tag("en-CA")
                    Text("English (Australia)").tag("en-AU")
                }
                Toggle("Picky mode (extra style and typography suggestions)", isOn: $settings.pickyMode)
                HStack {
                    Circle().fill(ltInstalled ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(ltInstalled ? "Grammar engine: LanguageTool (offline)" : "LanguageTool not found. Using the basic macOS spell checker.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if !ltInstalled {
                    Text("For full grammar checking, run “bash scripts/install-languagetool.sh” from the Writely project folder in Terminal, then reopen Writely.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !settings.ignoredRules.isEmpty {
                    HStack {
                        Text("\(settings.ignoredRules.count) rule\(settings.ignoredRules.count == 1 ? "" : "s") turned off")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer()
                        Button("Turn all back on") {
                            settings.ignoredRules = []
                            Proofreader.shared.invalidateCache()
                        }
                    }
                }
            } header: { Text("Checking") }

            Section {
                Toggle("Open Writely when I log in", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, value in AppSettings.shared.launchAtLogin = value }
            } header: { Text("Startup") }
        }
        .formStyle(.grouped)
    }
}

private struct AITab: View {
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var ai = AIEngine.shared
    @LocalState private var testOutput = ""
    @LocalState private var testing = false

    var body: some View {
        Form {
            Section {
                Toggle("Enable AI rewriting (runs on this Mac)", isOn: $settings.aiEnabled)
                LabeledContent("Engine", value: ai.backendDescription)
                LabeledContent("Status", value: ai.status)
                if !ai.ollamaModels.isEmpty {
                    Picker("Ollama model", selection: $settings.preferredModel) {
                        Text("Automatic (best Qwen available)").tag("")
                        ForEach(ai.ollamaModels, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: settings.preferredModel) { _, _ in Task { await ai.refreshModels() } }
                }
                HStack {
                    Button("Refresh") { Task { await ai.refreshModels() } }
                    Button(testing ? "Testing…" : "Test AI") {
                        testing = true
                        Task {
                            do {
                                testOutput = try await ai.rewrite("i has went to the store yesterday and buyed a apple", mode: .fix)
                            } catch {
                                testOutput = error.localizedDescription
                            }
                            testing = false
                        }
                    }
                    .disabled(testing)
                }
                if !testOutput.isEmpty {
                    Text(testOutput).font(.system(size: 12)).textSelection(.enabled)
                }
            } header: { Text("Model") }

            Section {
                Text("Writely uses Qwen through Ollama when it is installed (Qwen 3.5 4B is recommended: fast and accurate). It starts Ollama automatically. Without Ollama it falls back to the built-in Qwen 2.5 1.5B model. Nothing you write leaves your Mac.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("Built-in model", value: ai.bundledModelInstalled ? "Installed" : "Not installed")
            } header: { Text("About") }
        }
        .formStyle(.grouped)
    }
}

private struct AppsTab: View {
    @ObservedObject var settings = AppSettings.shared
    @LocalState private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Live checking is paused in these apps.").font(.system(size: 13, weight: .medium))
            Toggle("Check text fields in web browsers when the extension isn't installed", isOn: $settings.checkInBrowsers)
                .font(.system(size: 12))
            List(selection: $selection) {
                ForEach(settings.disabledApps, id: \.self) { bundleID in
                    HStack {
                        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                            Text(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
                        } else {
                            Image(systemName: "app").frame(width: 18, height: 18)
                            Text(bundleID)
                        }
                        Spacer()
                        Text(bundleID).font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    .tag(bundleID)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            HStack {
                Button("Add App…") { addApp() }
                Button("Remove") {
                    if let selection { settings.setApp(selection, disabled: false) }
                    selection = nil
                }
                .disabled(selection == nil)
                Spacer()
                Button("Restore defaults") { settings.disabledApps = AppSettings.defaultDisabledApps }
            }
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier { settings.setApp(id, disabled: true) }
        }
    }
}

private struct DictionaryTab: View {
    @ObservedObject var dictionary = UserDictionary.shared
    @LocalState private var newWord = ""
    @LocalState private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Words Writely won't flag as misspelled.").font(.system(size: 13, weight: .medium))
            HStack {
                TextField("Add a word", text: $newWord).onSubmit(add)
                Button("Add", action: add).disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            List(selection: $selection) {
                ForEach(dictionary.sortedWords, id: \.self) { Text($0).tag($0) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            HStack {
                Button("Remove") {
                    if let selection { dictionary.remove(selection); Proofreader.shared.invalidateCache() }
                    selection = nil
                }
                .disabled(selection == nil)
                Spacer()
                Text("\(dictionary.words.count) words").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func add() {
        dictionary.add(newWord)
        Proofreader.shared.invalidateCache()
        newWord = ""
    }
}

private struct BrowserTab: View {
    @LocalState private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Writely for Chrome, Edge, Brave and Arc").font(.system(size: 15, weight: .semibold))
            Text("The extension checks text boxes on websites (Gmail, Docs comments, LinkedIn, ChatGPT…) using this app's engine. It only talks to Writely on this Mac.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                step(1, "Open chrome://extensions in your browser and turn on Developer mode (top right).")
                step(2, "Click “Load unpacked” and choose the Writely Extension folder.")
                step(3, "Keep Writely running. Click the extension’s icon to pause it on a site.")
            }
            HStack {
                Button("Show Extension Folder") { revealExtension() }
                Button("Copy chrome://extensions") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("chrome://extensions", forType: .string)
                    status = "Copied. Paste it into the address bar."
                }
            }
            HStack(spacing: 6) {
                Circle().fill(LocalAPIServer.shared.extensionRecentlyActive ? Color.green : Color.secondary.opacity(0.4)).frame(width: 8, height: 8)
                Text(LocalAPIServer.shared.extensionRecentlyActive ? "Extension connected" : "Extension hasn't connected yet")
                Text(LocalAPIServer.shared.port.map { "· local port \($0)" } ?? "· local API not running").foregroundStyle(.tertiary)
            }
            .font(.system(size: 12))
            if !status.isEmpty { Text(status).font(.system(size: 11)).foregroundStyle(.secondary) }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number)").font(.system(size: 11, weight: .bold)).frame(width: 18, height: 18)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func revealExtension() {
        guard let source = Bundle.main.resourceURL?.appendingPathComponent("Extension") else { return }
        // Copy to a stable place: browsers keep pointing at the folder you loaded.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Writely/Extension")
        try? FileManager.default.removeItem(at: support)
        try? FileManager.default.createDirectory(at: support.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? FileManager.default.copyItem(at: source, to: support)) != nil {
            NSWorkspace.shared.activateFileViewerSelecting([support])
            status = "Choose this “Extension” folder in “Load unpacked”."
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([source])
        }
    }
}
