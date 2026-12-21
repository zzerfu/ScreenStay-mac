import Foundation

enum AgentInstallerError: LocalizedError {
    case invalidJSON(path: String)
    case unsupportedStructure(path: String, detail: String)
    case writeFailed(path: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let path):
            return "配置文件不是有效的 JSON，已跳过以避免覆盖：\(path)"
        case .unsupportedStructure(let path, let detail):
            return "配置文件结构不兼容（\(path)）：\(detail)"
        case .writeFailed(let path, let underlying):
            return "写入配置文件失败（\(path)）：\(underlying.localizedDescription)"
        }
    }
}

struct AgentIntegrationStatus: Equatable {
    let agent: AgentKind
    let detected: Bool
    let hookInstalled: Bool
    let hookNeedsRepair: Bool
    let sessionLogAvailable: Bool
    let configPath: String
    let modeDescription: String
    let yamlSnippet: String?
}

struct AgentInstallResult {
    let agent: AgentKind
    let configPath: String
    let backupPath: String?
    let yamlSnippet: String?
}

/// Safely detects installed AI agents and performs idempotent, backed-up
/// installation/removal of ScreenStay hook entries without touching unrelated
/// user configuration.
final class AgentHookInstaller {
    private static let antigravityHookKey = "screenstay-keep-awake"

    private let homeDirectory: URL
    private let executablePath: String
    private let isRealUserHome: Bool

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        executablePath: String? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.isRealUserHome = homeDirectory.standardizedFileURL.path
            == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path

        if let executablePath {
            self.executablePath = executablePath
        } else {
            let preferred = "/Applications/ScreenStay.app/Contents/MacOS/ScreenStay"
            if FileManager.default.isExecutableFile(atPath: preferred) {
                self.executablePath = preferred
            } else {
                self.executablePath = Bundle.main.executablePath ?? preferred
            }
        }
    }

    func configURL(for agent: AgentKind) -> URL {
        if let url = configURLs(for: agent).first {
            return url
        }
        switch agent {
        case .gemini:
            return homeDirectory.appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Logs")
        default:
            return homeDirectory.appendingPathComponent("Library/Application Support/DoubaoWork/sdk_storage/log")
        }
    }

    func configURLs(for agent: AgentKind) -> [URL] {
        switch agent {
        case .claudeCode:
            return [homeDirectory.appendingPathComponent(".claude/settings.json")]
        case .codex:
            return [homeDirectory.appendingPathComponent(".codex/hooks.json")]
        case .antigravity:
            return [homeDirectory.appendingPathComponent(".gemini/config/hooks.json")]
        case .gemini:
            return []
        case .cursor:
            return [homeDirectory.appendingPathComponent(".cursor/hooks.json")]
        case .deepseekHarness:
            return [homeDirectory.appendingPathComponent(".dsh/screenstay-hooks.json")]
        case .workbuddy:
            return [homeDirectory.appendingPathComponent(".workbuddy/settings.json")]
        case .trae:
            let fm = FileManager.default
            let intlURL = homeDirectory.appendingPathComponent(".trae/hooks.json")
            let cnURL = homeDirectory.appendingPathComponent(".trae-cn/hooks.json")
            var urls: [URL] = []
            if isTraeIntlDetected() || fm.fileExists(atPath: intlURL.path) {
                urls.append(intlURL)
            }
            if isTraeCNDetected() || fm.fileExists(atPath: cnURL.path) {
                urls.append(cnURL)
            }
            if urls.isEmpty {
                urls.append(intlURL)
            }
            return urls
        case .qoder:
            let fm = FileManager.default
            let intlURL = homeDirectory.appendingPathComponent(".qoder/settings.json")
            let cnURL = homeDirectory.appendingPathComponent(".qoder-cn/settings.json")
            var urls: [URL] = []
            if isQoderIntlDetected() || fm.fileExists(atPath: intlURL.path) {
                urls.append(intlURL)
            }
            if isQoderCNDetected() || fm.fileExists(atPath: cnURL.path) {
                urls.append(cnURL)
            }
            if urls.isEmpty {
                urls.append(intlURL)
            }
            return urls
        case .zcode:
            return [homeDirectory.appendingPathComponent(".zcode/cli/config.json")]
        case .doubaoWork:
            return []
        }
    }

    func status(for agent: AgentKind) -> AgentIntegrationStatus {
        let detected = isAgentDetected(agent)
        let logAvailable = hasSessionLogRoot(agent)

        if !agent.supportsHooks {
            let logPath = configURL(for: agent).path
            let description: String
            if logAvailable {
                description = "日志监听中（零配置）"
            } else if detected {
                description = "已检测到（等待运行日志）"
            } else {
                description = "未检测到"
            }
            return AgentIntegrationStatus(
                agent: agent,
                detected: detected,
                hookInstalled: false,
                hookNeedsRepair: false,
                sessionLogAvailable: logAvailable,
                configPath: logPath,
                modeDescription: description,
                yamlSnippet: nil
            )
        }

        let urls = configURLs(for: agent)
        var installedCount = 0
        var anyStale = false

        for url in urls {
            let root = (try? loadJSONObjectIfPresent(at: url)) ?? nil
            if isHookInstalled(agent, root: root) {
                installedCount += 1
                if hasStaleExecutablePath(agent: agent, root: root) {
                    anyStale = true
                }
            }
        }

        let hookInstalled = installedCount > 0
        let hookNeedsRepair = hookInstalled && (anyStale || installedCount < urls.count)
        let configPath = urls.map(\.path).joined(separator: ", ")
        let snippet = agent == .deepseekHarness ? deepSeekSnippet(configPath: configPath) : nil

        let description: String
        if hookNeedsRepair {
            description = "路径失效 · 需修复"
        } else if agent == .deepseekHarness {
            if hookInstalled && logAvailable {
                description = "日志监听中 · 已生成独立 Hook"
            } else if logAvailable {
                description = "日志监听中（零配置）"
            } else if hookInstalled {
                description = "已生成独立 Hook（需挂载 Cordis）"
            } else if detected {
                description = "未生成 Hook（可零配置监听）"
            } else {
                description = "未检测到"
            }
        } else if agent == .trae {
            if hookInstalled && logAvailable {
                description = "日志监听中 · 已写入 Hook"
            } else if logAvailable {
                description = "日志监听中（零配置）"
            } else if hookInstalled {
                description = "已写入 Hook（需在 Trae 开启全局 Hooks）"
            } else if detected {
                description = "未接入"
            } else {
                description = "未检测到"
            }
        } else if hookInstalled {
            description = "Hook 已接入"
        } else if logAvailable {
            description = "日志监听中"
        } else if detected {
            description = "未接入"
        } else {
            description = "未检测到"
        }

        return AgentIntegrationStatus(
            agent: agent,
            detected: detected,
            hookInstalled: hookInstalled,
            hookNeedsRepair: hookNeedsRepair,
            sessionLogAvailable: logAvailable,
            configPath: configPath,
            modeDescription: description,
            yamlSnippet: snippet
        )
    }

    func allStatuses() -> [AgentIntegrationStatus] {
        AgentKind.allCases.map { status(for: $0) }
    }

    @discardableResult
    func install(agent: AgentKind) throws -> AgentInstallResult {
        guard agent.supportsHooks else {
            throw AgentInstallerError.unsupportedStructure(
                path: configURL(for: agent).path,
                detail: "\(agent.displayName) 通过本地运行日志零配置监听，无需写入 Hook"
            )
        }
        let urls = configURLs(for: agent)
        var prepared: [(url: URL, root: [String: Any])] = []

        for url in urls {
            var root = try loadJSONObjectIfPresent(at: url) ?? [:]

            switch agent {
            case .claudeCode:
                try installClaudeStyle(into: &root, agent: .claudeCode, events: [
                    "UserPromptSubmit", "PostToolUse", "Notification", "Stop", "SessionEnd"
                ], timeoutSeconds: 5, path: url.path)
            case .codex:
                try installCodexStyle(into: &root, path: url.path)
            case .antigravity:
                try installAntigravityStyle(into: &root, path: url.path)
            case .cursor:
                try installCursorStyle(into: &root, path: url.path)
            case .deepseekHarness:
                try installClaudeStyle(into: &root, agent: .deepseekHarness, events: [
                    "UserPromptSubmit", "PostToolUse", "Notification", "Stop", "SessionEnd"
                ], timeoutSeconds: 5, path: url.path)
            case .workbuddy:
                try installClaudeStyle(into: &root, agent: .workbuddy, events: [
                    "UserPromptSubmit", "PostToolUse", "Notification", "Stop", "SessionEnd"
                ], timeoutSeconds: 5, path: url.path)
            case .trae:
                try installTraeStyle(into: &root, path: url.path)
            case .qoder:
                try installClaudeStyle(into: &root, agent: .qoder, events: [
                    "UserPromptSubmit", "PostToolUse", "Notification", "Stop", "SessionEnd"
                ], timeoutSeconds: 5, path: url.path)
            case .zcode:
                try installZCodeStyle(into: &root, path: url.path)
            case .gemini, .doubaoWork:
                break
            }
            prepared.append((url: url, root: root))
        }

        var firstBackupPath: String?
        for item in prepared {
            let backup = try backupAndWriteJSON(item.root, to: item.url)
            if firstBackupPath == nil {
                firstBackupPath = backup
            }
        }

        let joinedPaths = urls.map(\.path).joined(separator: ", ")
        let snippet = agent == .deepseekHarness ? deepSeekSnippet(configPath: joinedPaths) : nil
        return AgentInstallResult(
            agent: agent,
            configPath: joinedPaths,
            backupPath: firstBackupPath,
            yamlSnippet: snippet
        )
    }

    @discardableResult
    func uninstall(agent: AgentKind) throws -> Bool {
        guard agent.supportsHooks else {
            return false
        }
        let fm = FileManager.default
        let targetURLs: [URL]
        if agent == .trae {
            targetURLs = [
                homeDirectory.appendingPathComponent(".trae/hooks.json"),
                homeDirectory.appendingPathComponent(".trae-cn/hooks.json")
            ]
        } else if agent == .qoder {
            targetURLs = [
                homeDirectory.appendingPathComponent(".qoder/settings.json"),
                homeDirectory.appendingPathComponent(".qoder-cn/settings.json")
            ]
        } else {
            targetURLs = [configURL(for: agent)]
        }

        var anyChanged = false
        for url in targetURLs {
            guard fm.fileExists(atPath: url.path) else {
                continue
            }

            if agent == .deepseekHarness {
                try createBackupIfNeeded(at: url)
                try fm.removeItem(at: url)
                anyChanged = true
                continue
            }

            guard var root = try loadJSONObjectIfPresent(at: url) else {
                continue
            }

            var changed = false

            if agent == .antigravity {
                if root.removeValue(forKey: Self.antigravityHookKey) != nil {
                    changed = true
                }
            } else if agent == .zcode, var hooks = root["hooks"] as? [String: Any] {
                if var events = hooks["events"] as? [String: Any] {
                    var newEvents: [String: Any] = [:]
                    for (event, value) in events {
                        guard let entries = value as? [Any] else {
                            newEvents[event] = value
                            continue
                        }
                        let cleaned = removeScreenStayEntries(from: entries, changed: &changed)
                        if !cleaned.isEmpty {
                            newEvents[event] = cleaned
                        } else if !entries.isEmpty {
                            changed = true
                        }
                    }
                    events = newEvents
                    if events.isEmpty {
                        hooks.removeValue(forKey: "events")
                    } else {
                        hooks["events"] = events
                    }
                }
                let remainingOtherKeys = hooks.keys.filter { $0 != "enabled" }
                if remainingOtherKeys.isEmpty {
                    root.removeValue(forKey: "hooks")
                } else {
                    root["hooks"] = hooks
                }
            } else if var hooks = root["hooks"] as? [String: Any] {
                var newHooks: [String: Any] = [:]
                for (event, value) in hooks {
                    guard let entries = value as? [Any] else {
                        newHooks[event] = value
                        continue
                    }
                    let cleaned = removeScreenStayEntries(from: entries, changed: &changed)
                    if !cleaned.isEmpty {
                        newHooks[event] = cleaned
                    } else if !entries.isEmpty {
                        changed = true
                    }
                }
                hooks = newHooks
                let isDedicatedHooksFile = (agent == .codex || agent == .cursor || agent == .trae)
                if hooks.isEmpty && !isDedicatedHooksFile {
                    root.removeValue(forKey: "hooks")
                } else {
                    root["hooks"] = hooks
                }
            }

            if changed {
                _ = try backupAndWriteJSON(root, to: url)
                anyChanged = true
            }
        }
        return anyChanged
    }

    func installAllDetected() -> (installed: [AgentInstallResult], errors: [(AgentKind, Error)]) {
        var installed: [AgentInstallResult] = []
        var errors: [(AgentKind, Error)] = []

        for agent in AgentKind.allCases where agent.supportsHooks && isAgentDetected(agent) {
            do {
                let result = try install(agent: agent)
                installed.append(result)
            } catch {
                errors.append((agent, error))
            }
        }
        return (installed, errors)
    }

    func agentsNeedingHookRepair() -> [AgentKind] {
        allStatuses()
            .filter { $0.hookInstalled && $0.hookNeedsRepair }
            .map(\.agent)
    }

    func repairStaleHooks() -> (repaired: [AgentInstallResult], errors: [(AgentKind, Error)]) {
        var repaired: [AgentInstallResult] = []
        var errors: [(AgentKind, Error)] = []

        for agent in agentsNeedingHookRepair() {
            do {
                let result = try install(agent: agent)
                repaired.append(result)
            } catch {
                errors.append((agent, error))
            }
        }
        return (repaired, errors)
    }

    func uninstallAll() -> (removed: [AgentKind], errors: [(AgentKind, Error)]) {
        var removed: [AgentKind] = []
        var errors: [(AgentKind, Error)] = []

        for agent in AgentKind.allCases {
            do {
                if try uninstall(agent: agent) {
                    removed.append(agent)
                }
            } catch {
                errors.append((agent, error))
            }
        }
        return (removed, errors)
    }

    // MARK: - Detection

    private func dirExists(_ relative: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: homeDirectory.appendingPathComponent(relative).path,
            isDirectory: &isDir
        ) && isDir.boolValue
    }

    private func fileExists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: homeDirectory.appendingPathComponent(relative).path)
    }

    private func appExists(_ names: [String]) -> Bool {
        guard isRealUserHome else { return false }
        let fm = FileManager.default
        for name in names {
            if fm.fileExists(atPath: "/Applications/\(name)")
                || fm.fileExists(atPath: homeDirectory.appendingPathComponent("Applications/\(name)").path) {
                return true
            }
        }
        return false
    }

    private func binaryExists(_ names: [String]) -> Bool {
        guard isRealUserHome else { return false }
        let fm = FileManager.default
        let prefixes = ["/opt/homebrew/bin", "/usr/local/bin", homeDirectory.appendingPathComponent(".local/bin").path]
        for prefix in prefixes {
            for name in names {
                if fm.isExecutableFile(atPath: "\(prefix)/\(name)") {
                    return true
                }
            }
        }
        return false
    }

    private func isTraeCNDetected() -> Bool {
        dirExists(".trae-cn")
            || dirExists("Library/Application Support/Trae CN")
            || dirExists("Library/Application Support/TRAE CN")
            || dirExists("Library/Application Support/TraeCN")
            || appExists(["Trae CN.app", "TRAE CN.app", "TraeCN.app", "TRAECN.app"])
            || binaryExists(["trae-cn"])
    }

    private func isTraeIntlDetected() -> Bool {
        dirExists(".trae")
            || dirExists("Library/Application Support/Trae")
            || dirExists("Library/Application Support/TRAE")
            || appExists(["Trae.app", "TRAE.app"])
            || binaryExists(["trae"])
    }

    private func isQoderCNDetected() -> Bool {
        dirExists(".qoder-cn")
            || dirExists("Library/Application Support/com.qodercn.app.stable")
            || dirExists("Library/Application Support/Qoder CN")
            || appExists(["Qoder CN.app", "QoderCN.app"])
            || binaryExists(["qoder-cn", "qodercli-cn"])
    }

    private func isQoderIntlDetected() -> Bool {
        dirExists(".qoder")
            || dirExists("Library/Application Support/com.qoder.app.stable")
            || appExists(["Qoder.app"])
            || binaryExists(["qoder", "qodercli"])
    }

    func isAgentDetected(_ agent: AgentKind) -> Bool {
        switch agent {
        case .claudeCode:
            return dirExists(".claude")
                || dirExists("Library/Application Support/Claude")
                || dirExists("Library/Application Support/Claude-3p")
                || appExists(["Claude.app"])
                || binaryExists(["claude"])
        case .codex:
            return dirExists(".codex") || appExists(["ChatGPT.app", "Codex.app"]) || binaryExists(["codex"])
        case .antigravity:
            return dirExists(".gemini/config") || dirExists(".gemini/antigravity")
                || appExists(["Antigravity.app"]) || binaryExists(["agy"])
        case .gemini:
            return dirExists("Library/Caches/com.google.GeminiMacOS/Logs")
                || dirExists("Library/Application Support/com.google.GeminiMacOS")
                || appExists(["Gemini.app"])
        case .cursor:
            return dirExists(".cursor") || appExists(["Cursor.app"])
                || dirExists("Library/Application Support/Cursor")
        case .deepseekHarness:
            return dirExists(".dsh") || appExists(["DeepSeek.app"]) || binaryExists(["dsh"])
        case .workbuddy:
            return dirExists(".workbuddy") || appExists(["WorkBuddy.app"])
                || dirExists("Library/Application Support/WorkBuddy")
        case .trae:
            return isTraeCNDetected() || isTraeIntlDetected()
        case .qoder:
            return isQoderCNDetected()
                || isQoderIntlDetected()
                || dirExists("Library/Application Support/Qoder")
        case .zcode:
            return dirExists(".zcode")
                || dirExists("Library/Application Support/ZCode")
                || appExists(["ZCode.app"])
                || binaryExists(["zcode", "zcode-cli"])
        case .doubaoWork:
            return dirExists("Library/Application Support/DoubaoWork")
                || appExists(["DoubaoWork.app", "豆包工作.app"])
        }
    }

    func hasSessionLogRoot(_ agent: AgentKind) -> Bool {
        let fm = FileManager.default
        let relatives: [String]
        switch agent {
        case .deepseekHarness:
            relatives = [".dsh/sessions"]
        case .codex:
            relatives = [".codex/sessions"]
        case .claudeCode:
            relatives = [
                ".claude/projects",
                "Library/Application Support/Claude/local-agent-mode-sessions",
                "Library/Application Support/Claude-3p/local-agent-mode-sessions",
                "Library/Application Support/Claude/claude-code-sessions",
                "Library/Application Support/Claude-3p/claude-code-sessions"
            ]
        case .antigravity:
            relatives = [
                ".gemini/antigravity/brain",
                ".gemini/antigravity-cli/brain",
                ".gemini/antigravity-ide/brain"
            ]
        case .trae:
            relatives = [
                "Library/Application Support/Trae CN/logs",
                "Library/Application Support/TRAE CN/logs",
                "Library/Application Support/TraeCN/logs",
                "Library/Application Support/Trae/logs",
                "Library/Application Support/TRAE/logs"
            ]
        case .qoder:
            relatives = [".qoder/projects", ".qoder-cn/projects"]
        case .gemini:
            relatives = ["Library/Caches/com.google.GeminiMacOS/Logs"]
        case .doubaoWork:
            relatives = ["Library/Application Support/DoubaoWork/sdk_storage/log"]
        case .cursor, .workbuddy, .zcode:
            return false
        }

        return relatives.contains { rel in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: homeDirectory.appendingPathComponent(rel).path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    func isHookInstalled(_ agent: AgentKind) -> Bool {
        let fm = FileManager.default
        return configURLs(for: agent).contains { url in
            guard fm.fileExists(atPath: url.path),
                  let root = try? loadJSONObjectIfPresent(at: url) else {
                return false
            }
            return isHookInstalled(agent, root: root)
        }
    }

    private func isHookInstalled(_ agent: AgentKind, root: [String: Any]?) -> Bool {
        guard let root else { return false }

        if agent == .antigravity {
            if let entry = root[Self.antigravityHookKey] as? [String: Any] {
                return (entry["enabled"] as? Bool) ?? true
            }
            return containsScreenStayCommand(in: root)
        }

        if agent == .zcode {
            guard let hooks = root["hooks"] as? [String: Any],
                  (hooks["enabled"] as? Bool) == true,
                  let events = hooks["events"] else {
                return false
            }
            return containsScreenStayCommand(in: events)
        }

        return containsScreenStayCommand(in: root)
    }

    private func hasStaleExecutablePath(agent: AgentKind, root: [String: Any]?) -> Bool {
        guard let root else { return false }
        let searchScope: Any
        if agent == .antigravity, let entry = root[Self.antigravityHookKey] {
            searchScope = entry
        } else if agent == .zcode,
                  let hooks = root["hooks"] as? [String: Any],
                  let events = hooks["events"] {
            searchScope = events
        } else {
            searchScope = root
        }

        let paths = installedHookExecutablePaths(in: searchScope)
        guard !paths.isEmpty else { return true }

        let currentResolved = URL(fileURLWithPath: executablePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let fm = FileManager.default
        return paths.contains { path in
            guard fm.isExecutableFile(atPath: path) else { return true }
            let resolved = URL(fileURLWithPath: path)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            return resolved != currentResolved
        }
    }

    private func installedHookExecutablePaths(in value: Any) -> Set<String> {
        var result = Set<String>()
        if let str = value as? String {
            if let exe = extractScreenStayExecutablePath(from: str) {
                result.insert(exe)
            }
        } else if let array = value as? [Any] {
            for item in array {
                result.formUnion(installedHookExecutablePaths(in: item))
            }
        } else if let dict = value as? [String: Any] {
            for item in dict.values {
                result.formUnion(installedHookExecutablePaths(in: item))
            }
        }
        return result
    }

    private func extractScreenStayExecutablePath(from command: String) -> String? {
        guard isScreenStayCommand(command) else { return nil }

        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "\" --hook ") {
            var prefix = String(trimmed[..<range.lowerBound])
            if prefix.hasPrefix("\"") {
                prefix.removeFirst()
            }
            let unescaped = prefix
                .replacingOccurrences(of: "\\`", with: "`")
                .replacingOccurrences(of: "\\$", with: "$")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
            return unescaped.isEmpty ? nil : unescaped
        }

        if let range = trimmed.range(of: "' --hook ") {
            var prefix = String(trimmed[..<range.lowerBound])
            if prefix.hasPrefix("'") {
                prefix.removeFirst()
            }
            return prefix.isEmpty ? nil : prefix
        }

        if let range = trimmed.range(of: " --hook ") {
            let prefix = String(trimmed[..<range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return prefix.isEmpty ? nil : prefix
        }

        return nil
    }

    // MARK: - Per-agent writers

    private func commandString(agent: AgentKind, event: String) -> String {
        let safeExe = shellQuotedIfNeeded(executablePath)
        return "\(safeExe) --hook \(agent.cliName) \(event)"
    }

    private func shellQuotedIfNeeded(_ path: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        if path.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return path
        }
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
        return "\"\(escaped)\""
    }

    private func extractHooksDictionary(from root: [String: Any], path: String) throws -> [String: Any] {
        guard let rawHooks = root["hooks"] else {
            return [:]
        }
        guard let dict = rawHooks as? [String: Any] else {
            throw AgentInstallerError.unsupportedStructure(
                path: path,
                detail: "\"hooks\" 字段不是对象，已跳过以避免覆盖"
            )
        }
        return dict
    }

    private func extractEventArray(from hooks: [String: Any], event: String, path: String) throws -> [Any] {
        guard let rawEvent = hooks[event] else {
            return []
        }
        guard let array = rawEvent as? [Any] else {
            throw AgentInstallerError.unsupportedStructure(
                path: path,
                detail: "事件 \"\(event)\" 的配置不是数组，已跳过以避免覆盖"
            )
        }
        return array
    }

    private func installClaudeStyle(
        into root: inout [String: Any],
        agent: AgentKind,
        events: [String],
        timeoutSeconds: Int,
        path: String
    ) throws {
        var hooks = try extractHooksDictionary(from: root, path: path)
        for event in events {
            let existing = try extractEventArray(from: hooks, event: event, path: path)
            var dummy = false
            var cleaned = removeScreenStayEntries(from: existing, changed: &dummy)
            let group: [String: Any] = [
                "matcher": "",
                "hooks": [
                    [
                        "type": "command",
                        "command": commandString(agent: agent, event: event),
                        "timeout": timeoutSeconds
                    ]
                ]
            ]
            cleaned.append(group)
            hooks[event] = cleaned
        }
        root["hooks"] = hooks
    }

    private func installZCodeStyle(into root: inout [String: Any], path: String) throws {
        var hooks = try extractHooksDictionary(from: root, path: path)
        var eventsDict: [String: Any]
        if let rawEvents = hooks["events"] {
            guard let dict = rawEvents as? [String: Any] else {
                throw AgentInstallerError.unsupportedStructure(
                    path: path,
                    detail: "\"hooks.events\" 字段不是对象，已跳过以避免覆盖"
                )
            }
            eventsDict = dict
        } else {
            eventsDict = [:]
        }

        let targetEvents = [
            "UserPromptSubmit",
            "PostToolUse",
            "PostToolUseFailure",
            "PermissionRequest",
            "Stop"
        ]
        for event in targetEvents {
            let existing = try extractEventArray(from: eventsDict, event: event, path: path)
            var dummy = false
            var cleaned = removeScreenStayEntries(from: existing, changed: &dummy)
            let group: [String: Any] = [
                "hooks": [
                    [
                        "type": "command",
                        "command": commandString(agent: .zcode, event: event),
                        "timeoutMs": 5000
                    ]
                ]
            ]
            cleaned.append(group)
            eventsDict[event] = cleaned
        }

        hooks["enabled"] = true
        hooks["events"] = eventsDict
        root["hooks"] = hooks
    }

    private func installCodexStyle(into root: inout [String: Any], path: String) throws {
        let events = ["UserPromptSubmit", "PostToolUse", "PermissionRequest", "Stop", "SessionEnd", "Interrupt"]
        var hooks = try extractHooksDictionary(from: root, path: path)
        for event in events {
            let existing = try extractEventArray(from: hooks, event: event, path: path)
            var dummy = false
            var cleaned = removeScreenStayEntries(from: existing, changed: &dummy)
            let group: [String: Any] = [
                "hooks": [
                    [
                        "type": "command",
                        "command": commandString(agent: .codex, event: event),
                        "timeout": 5
                    ]
                ]
            ]
            cleaned.append(group)
            hooks[event] = cleaned
        }
        root["hooks"] = hooks
    }

    private func installAntigravityStyle(into root: inout [String: Any], path: String) throws {
        if let existingEntry = root[Self.antigravityHookKey], !containsScreenStayCommand(in: existingEntry) {
            throw AgentInstallerError.unsupportedStructure(
                path: path,
                detail: "\"\(Self.antigravityHookKey)\" 已被其他配置占用，已跳过以避免覆盖"
            )
        }
        let entry: [String: Any] = [
            "enabled": true,
            "PreInvocation": [
                [
                    "type": "command",
                    "command": commandString(agent: .antigravity, event: "PreInvocation"),
                    "timeout": 5
                ]
            ],
            "PostToolUse": [
                [
                    "matcher": "*",
                    "hooks": [
                        [
                            "type": "command",
                            "command": commandString(agent: .antigravity, event: "PostToolUse"),
                            "timeout": 5
                        ]
                    ]
                ]
            ],
            "PostInvocation": [
                [
                    "type": "command",
                    "command": commandString(agent: .antigravity, event: "PostInvocation"),
                    "timeout": 5
                ]
            ],
            "Stop": [
                [
                    "type": "command",
                    "command": commandString(agent: .antigravity, event: "Stop"),
                    "timeout": 5
                ]
            ]
        ]
        root[Self.antigravityHookKey] = entry
    }

    private func installCursorStyle(into root: inout [String: Any], path: String) throws {
        if root["version"] == nil {
            root["version"] = 1
        }
        let events = ["beforeSubmitPrompt", "postToolUse", "stop"]
        var hooks = try extractHooksDictionary(from: root, path: path)
        for event in events {
            let existing = try extractEventArray(from: hooks, event: event, path: path)
            var dummy = false
            var cleaned = removeScreenStayEntries(from: existing, changed: &dummy)
            cleaned.append([
                "command": commandString(agent: .cursor, event: event)
            ])
            hooks[event] = cleaned
        }
        root["hooks"] = hooks
    }

    private func installTraeStyle(into root: inout [String: Any], path: String) throws {
        if root["version"] == nil {
            root["version"] = 1
        }
        let events = ["UserPromptSubmit", "PostToolUse", "Notification", "Stop"]
        var hooks = try extractHooksDictionary(from: root, path: path)

        let hasNestedGroups = hooks.values.contains { value in
            guard let array = value as? [Any] else { return false }
            return array.contains { ($0 as? [String: Any])?["hooks"] is [Any] }
        }
        let hasFlatItems = hooks.values.contains { value in
            guard let array = value as? [Any] else { return false }
            return array.contains { item in
                guard let dict = item as? [String: Any] else { return false }
                return dict["command"] is String && dict["hooks"] == nil
            }
        }
        let usesLegacyFlatFormat = hasFlatItems && !hasNestedGroups

        for event in events {
            let existing = try extractEventArray(from: hooks, event: event, path: path)
            var dummy = false
            var cleaned = removeScreenStayEntries(from: existing, changed: &dummy)

            if usesLegacyFlatFormat {
                let handler: [String: Any] = [
                    "name": Self.antigravityHookKey,
                    "enabled": true,
                    "type": "command",
                    "command": commandString(agent: .trae, event: event)
                ]
                cleaned.append(handler)
            } else {
                var group: [String: Any] = [
                    "hooks": [
                        [
                            "type": "command",
                            "command": commandString(agent: .trae, event: event),
                            "timeout": 5
                        ]
                    ]
                ]
                if event == "PostToolUse" || event == "Notification" {
                    group["matcher"] = "*"
                }
                cleaned.append(group)
            }
            hooks[event] = cleaned
        }
        root["hooks"] = hooks
    }

    private func deepSeekSnippet(configPath: String) -> String {
        """
        - insert:
          - id: hooks-claude-code
            name: '@deepseek-ai/dsh-hooks-claude-code'
            config:
              configPath: \(configPath)
        """
    }

    // MARK: - JSON & cleanup helpers

    private func isScreenStayCommand(_ command: String) -> Bool {
        command.contains("ScreenStay --hook ")
            || command.contains("ScreenStay\" --hook ")
            || command.contains("ScreenStay' --hook ")
    }

    private func containsScreenStayCommand(in value: Any) -> Bool {
        if let str = value as? String {
            return isScreenStayCommand(str)
        }
        if let array = value as? [Any] {
            return array.contains { containsScreenStayCommand(in: $0) }
        }
        if let dict = value as? [String: Any] {
            return dict.values.contains { containsScreenStayCommand(in: $0) }
        }
        return false
    }

    private func removeScreenStayEntries(
        from entries: [Any],
        changed: inout Bool
    ) -> [Any] {
        var result: [Any] = []
        for rawEntry in entries {
            guard let entry = rawEntry as? [String: Any] else {
                result.append(rawEntry)
                continue
            }
            if let cmd = entry["command"] as? String, isScreenStayCommand(cmd) {
                changed = true
                continue
            }
            if let name = entry["name"] as? String, name == Self.antigravityHookKey {
                changed = true
                continue
            }
            if let nested = entry["hooks"] as? [Any] {
                var nestedChanged = false
                let filteredNested = nested.filter { rawItem in
                    guard let item = rawItem as? [String: Any] else { return true }
                    if let cmd = item["command"] as? String, isScreenStayCommand(cmd) {
                        nestedChanged = true
                        return false
                    }
                    if let name = item["name"] as? String, name == Self.antigravityHookKey {
                        nestedChanged = true
                        return false
                    }
                    return true
                }
                if nestedChanged {
                    changed = true
                }
                if filteredNested.isEmpty {
                    if !nested.isEmpty {
                        changed = true
                    }
                    continue
                }
                var copy = entry
                copy["hooks"] = filteredNested
                result.append(copy)
                continue
            }
            result.append(entry)
        }
        return result
    }

    private func loadJSONObjectIfPresent(at url: URL) throws -> [String: Any]? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return nil
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AgentInstallerError.invalidJSON(path: url.path)
        }

        if let text = String(data: data, encoding: .utf8),
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }

        guard let parsed = try? JSONSerialization.jsonObject(with: data),
              let dict = parsed as? [String: Any] else {
            throw AgentInstallerError.invalidJSON(path: url.path)
        }
        return dict
    }

    @discardableResult
    private func createBackupIfNeeded(at url: URL) throws -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let backupURL = URL(fileURLWithPath: url.path + ".screenstay.bak")
        guard !fm.fileExists(atPath: backupURL.path) else {
            return backupURL.path
        }
        do {
            try fm.copyItem(at: url, to: backupURL)
            return backupURL.path
        } catch {
            throw AgentInstallerError.writeFailed(path: backupURL.path, underlying: error)
        }
    }

    private func backupAndWriteJSON(_ object: [String: Any], to url: URL) throws -> String? {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            throw AgentInstallerError.writeFailed(path: url.path, underlying: error)
        }

        let backupPath = try createBackupIfNeeded(at: url)

        do {
            let options: JSONSerialization.WritingOptions = [
                .prettyPrinted,
                .sortedKeys,
                .withoutEscapingSlashes
            ]
            var data = try JSONSerialization.data(withJSONObject: object, options: options)
            data.append(0x0A)
            try data.write(to: url, options: .atomic)
            return backupPath
        } catch {
            throw AgentInstallerError.writeFailed(path: url.path, underlying: error)
        }
    }
}
