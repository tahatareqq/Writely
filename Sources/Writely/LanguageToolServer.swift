import Foundation

/// Runs the offline LanguageTool server (Java) on a private loopback port and
/// talks to it over HTTP. One instance per app; the old app started a second JVM
/// from the browser helper, which is gone now.
@MainActor
final class LanguageToolServer {
    static let shared = LanguageToolServer()

    enum State: Equatable {
        case notInstalled
        case stopped
        case starting
        case ready
        case failed(String)
    }

    private struct Installation {
        let java: URL
        let jar: URL
        let libs: URL
    }

    private struct Response: Decodable {
        struct Match: Decodable {
            struct Replacement: Decodable { let value: String }
            struct Rule: Decodable {
                struct Category: Decodable { let id: String? }
                let id: String?
                let issueType: String?
                let category: Category?
            }
            let message: String
            let shortMessage: String?
            let offset: Int
            let length: Int
            let replacements: [Replacement]
            let rule: Rule?
        }
        let matches: [Match]
    }

    private(set) var state: State = .stopped
    private var process: Process?
    private var port: Int?
    private var startTask: Task<Bool, Never>?
    private var lastFailure: Date?
    private let session: URLSession
    private let pidFile: URL

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Writely", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        pidFile = support.appendingPathComponent("languagetool.pid")
        if locateInstallation() == nil { state = .notInstalled }
    }

    var isInstalled: Bool { locateInstallation() != nil }

    func warmUp() {
        Task { _ = await ensureRunning() }
    }

    func stop() {
        startTask?.cancel()
        startTask = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        port = nil
        try? FileManager.default.removeItem(at: pidFile)
        if state != .notInstalled { state = .stopped }
    }

    /// Returns nil when LanguageTool can't be used, so callers fall back.
    func check(_ text: String, language: String, picky: Bool, disabledRules: [String]) async -> [Issue]? {
        guard !text.isEmpty else { return [] }
        guard await ensureRunning(), let port else { return nil }
        var form = URLComponents()
        var items = [
            URLQueryItem(name: "text", value: text),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "enabledOnly", value: "false")
        ]
        if picky { items.append(URLQueryItem(name: "level", value: "picky")) }
        let disabled = (disabledRules + ["WHITESPACE_RULE"]).joined(separator: ",")
        items.append(URLQueryItem(name: "disabledRules", value: disabled))
        form.queryItems = items
        // URLComponents leaves "+" alone, which a form decoder reads as a space.
        let body = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v2/check")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = body?.data(using: .utf8)
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            return issues(from: decoded, in: text as NSString)
        } catch {
            // A crashed JVM shows up as a connection error; restart on the next call.
            if let process, !process.isRunning { self.process = nil; self.port = nil; state = .stopped }
            return nil
        }
    }

    // MARK: - Process management

    private func ensureRunning() async -> Bool {
        if state == .ready, let process, process.isRunning { return true }
        if let startTask { return await startTask.value }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < 20 { return false }
        let task = Task { await self.start() }
        startTask = task
        let ok = await task.value
        startTask = nil
        if !ok { lastFailure = Date() }
        return ok
    }

    private func start() async -> Bool {
        killOrphanFromPreviousRun()
        guard let install = locateInstallation() else {
            state = .notInstalled
            return false
        }
        state = .starting
        let port = Self.freePort() ?? Int.random(in: 41_000...58_000)
        let process = Process()
        process.executableURL = install.java
        process.arguments = [
            "-Xms128m", "-Xmx1024m", "-XX:+UseSerialGC", "-Djava.awt.headless=true",
            "-cp", "\(install.jar.path):\(install.libs.path)/*",
            "org.languagetool.server.HTTPServer",
            "--port", String(port), "--allow-origin", "*"
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            state = .failed("Java could not start: \(error.localizedDescription)")
            return false
        }
        self.process = process
        try? String(process.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)

        for _ in 0..<120 { // up to ~30 s on a cold start
            if Task.isCancelled { break }
            if !process.isRunning { break }
            if await isServerUp(port: port) {
                self.port = port
                state = .ready
                // The first request loads the English rules; do it now, not when the user types.
                _ = try? await session.data(from: URL(string: "http://127.0.0.1:\(port)/v2/check?language=en-US&text=Writely%20is%20ready.")!)
                return true
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if process.isRunning { process.terminate() }
        self.process = nil
        state = .failed("LanguageTool did not start in time.")
        return false
    }

    private func isServerUp(port: Int) async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v2/languages")!)
        request.timeoutInterval = 1
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// If Writely crashed last time its JVM may still be running; reclaim it.
    private func killOrphanFromPreviousRun() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        var buffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
           String(cString: buffer).hasSuffix("/java") {
            kill(pid, SIGTERM)
        }
        try? FileManager.default.removeItem(at: pidFile)
    }

    private func locateInstallation() -> Installation? {
        let fm = FileManager.default
        var roots: [URL] = []
        if let resources = Bundle.main.resourceURL {
            roots.append(resources.appendingPathComponent("LanguageTool"))
        }
        for domain in [FileManager.SearchPathDomainMask.userDomainMask, .localDomainMask] {
            if let support = fm.urls(for: .applicationSupportDirectory, in: domain).first {
                roots.append(support.appendingPathComponent("Writely/LanguageTool"))
                roots.append(support.appendingPathComponent("ClearWrite/LanguageTool"))
            }
        }
        for root in roots {
            let java = root.appendingPathComponent("JavaRuntime/Contents/Home/bin/java")
            guard fm.isExecutableFile(atPath: java.path) else { continue }
            let ltRoot = root.appendingPathComponent("LanguageTool")
            guard let versions = try? fm.contentsOfDirectory(at: ltRoot, includingPropertiesForKeys: nil) else { continue }
            for dir in versions.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                let jar = dir.appendingPathComponent("languagetool-server.jar")
                let libs = dir.appendingPathComponent("libs")
                if fm.fileExists(atPath: jar.path), fm.fileExists(atPath: libs.path) {
                    return Installation(java: java, jar: jar, libs: libs)
                }
            }
        }
        return nil
    }

    static func freePort() -> Int? {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { close(sock) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, len) }
        }
        guard bound == 0 else { return nil }
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
        }
        guard named == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    // MARK: - Mapping

    private func issues(from response: Response, in text: NSString) -> [Issue] {
        response.matches.compactMap { match in
            guard match.offset >= 0, match.length > 0, match.offset + match.length <= text.length else { return nil }
            let range = NSRange(location: match.offset, length: match.length)
            let original = text.substring(with: range)
            let ruleID = match.rule?.id ?? "LT"
            let categoryID = (match.rule?.category?.id ?? "").uppercased()
            let issueType = (match.rule?.issueType ?? "").lowercased()

            let category: IssueCategory
            if ruleID.contains("LOWERCASE") || ruleID.contains("UPPERCASE") || categoryID == "CASING" {
                category = .grammar // capitalization, e.g. "i" → "I"
            } else if categoryID == "TYPOS" || ruleID.hasPrefix("MORFOLOGIK") || (categoryID.isEmpty && issueType == "misspelling") {
                category = .spelling
            } else if categoryID == "PUNCTUATION" || categoryID == "TYPOGRAPHY" || issueType == "typographical" {
                category = .punctuation
            } else if ["STYLE", "REDUNDANCY", "PLAIN_ENGLISH", "WORDINESS", "REPETITIONS_STYLE"].contains(categoryID) || issueType == "style" {
                category = .style
            } else {
                category = .grammar
            }

            let replacements = Array(match.replacements.map(\.value).filter { $0 != original }.prefix(5))
            let short = (match.shortMessage?.isEmpty == false ? match.shortMessage! : category.title)
            return Issue(
                id: "\(ruleID):\(range.location):\(original)",
                location: range.location,
                length: range.length,
                original: original,
                replacements: replacements,
                message: Self.clean(match.message),
                shortMessage: short,
                category: category,
                ruleID: ruleID
            )
        }
    }

    private static func clean(_ message: String) -> String {
        message.replacingOccurrences(of: "<suggestion>", with: "“")
            .replacingOccurrences(of: "</suggestion>", with: "”")
    }
}
