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
        switch agent {
        case .claudeCode:
            return homeDirectory.appendingPathComponent(".claude/settings.json")
        case .codex:
            return homeDirectory.appendingPathComponent(".codex/hooks.json")
        case .gemini:
            return homeDirectory.appendingPathComponent(".gemini/settings.json")
        case .antigravity:
            return homeDirectory.appendingPathComponent(".gemini/config/hooks.json")
        case .cursor:
            return homeDirectory.appendingPathComponent(".cursor/hooks.json")
        case .deepseekHarness:
            return homeDirectory.appendingPathComponent(".dsh/screenstay-hooks.json")
        case .workbuddy:
            return homeDirectory.appendingPathComponent(".workbuddy/settings.json")
        case .trae:
            return homeDirectory.appendingPathComponent(".trae/hooks.json")
        }
    }

    func status(for agent: AgentKind) -> AgentIntegrationStatus {
        let detected = isAgentDetected(agent)
        let url = configURL(for: agent)
        let root = (try? loadJSONObjectIfPresent(at: url)) ?? nil
        let hookInstalled = isHookInstalled(agent, root: root)
        let hookNeedsRepair = hookInstalled && hasStaleExecutablePath(agent: agent, root: root)
        let logAvailable = hasSessionLogRoot(agent)
        let configPath = url.path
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
        let url = configURL(for: agent)
        var root = try loadJSONObjectIfPresent(at: url) ?? [:]

        switch agent {
        case .claudeCode:
            try installClaudeStyle(into: &root, agent: .claudeCode, events: [
                "UserPromptSubmit", "PostToolUse", "Notification", "Stop", "SessionEnd"
            ], timeoutSeconds: 5, path: url.path)
        case .codex:
            try installCodexStyle(into: &root, path: url.path)
        case .gemini:
            try installGeminiStyle(into: &root, path: url.path)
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
        }

        let backupPath = try backupAndWriteJSON(root, to: url)
        let snippet = agent == .deepseekHarness ? deepSeekSnippet(configPath: url.path) : nil
        return AgentInstallResult(
            agent: agent,
            configPath: url.path,
            backupPath: backupPath,
            yamlSnippet: snippet
        )
    }

    @discardableResult
    func uninstall(agent: AgentKind) throws -> Bool {
        let url = configURL(for: agent)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return false
        }

        if agent == .deepseekHarness {
            try createBackupIfNeeded(at: url)
            try fm.removeItem(at: url)
            return true
        }

        guard var root = try loadJSONObjectIfPresent(at: url) else {
            return false
        }

        var changed = false

        if agent == .antigravity {
            if root.removeValue(forKey: Self.antigravityHookKey) != nil {
                changed = true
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

        guard changed else { return false }
        _ = try backupAndWriteJSON(root, to: url)
        return true
    }

    func installAllDetected() -> (installed: [AgentInstallResult], errors: [(AgentKind, Error)]) {
        var installed: [AgentInstallResult] = []
        var errors: [(AgentKind, Error)] = []

        for agent in AgentKind.allCases where isAgentDetected(agent) {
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

    func isAgentDetected(_ agent: AgentKind) -> Bool {
        let fm = FileManager.default
        let home = homeDirectory

        func dirExists(_ relative: String) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: home.appendingPathComponent(relative).path, isDirectory: &isDir) && isDir.boolValue
        }

        func fileExists(_ relative: String) -> Bool {
            fm.fileExists(atPath: home.appendingPathComponent(relative).path)
        }

        func appExists(_ names: [String]) -> Bool {
            guard isRealUserHome else { return false }
            for name in names {
                if fm.fileExists(atPath: "/Applications/\(name)")
                    || fm.fileExists(atPath: home.appendingPathComponent("Applications/\(name)").path) {
                    return true
                }
            }
            return false
        }

        func binaryExists(_ names: [String]) -> Bool {
            guard isRealUserHome else { return false }
            let prefixes = ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path]
            for prefix in prefixes {
                for name in names {
                    if fm.isExecutableFile(atPath: "\(prefix)/\(name)") {
                        return true
                    }
                }
            }
            return false
        }

        switch agent {
        case .claudeCode:
            return dirExists(".claude") || appExists(["Claude.app"]) || binaryExists(["claude"])
        case .codex:
            return dirExists(".codex") || appExists(["ChatGPT.app", "Codex.app"]) || binaryExists(["codex"])
        case .gemini:
            return fileExists(".gemini/settings.json") || dirExists(".gemini/tmp") || binaryExists(["gemini"])
        case .antigravity:
            return dirExists(".gemini/config") || dirExists(".gemini/antigravity")
                || appExists(["Antigravity.app"]) || binaryExists(["agy"])
        case .cursor:
            return dirExists(".cursor") || appExists(["Cursor.app"])
                || dirExists("Library/Application Support/Cursor")
        case .deepseekHarness:
            return dirExists(".dsh") || appExists(["DeepSeek.app"]) || binaryExists(["dsh"])
        case .workbuddy:
            return dirExists(".workbuddy") || appExists(["WorkBuddy.app"])
                || dirExists("Library/Application Support/WorkBuddy")
        case .trae:
            return dirExists(".trae") || appExists(["Trae.app", "TRAE.app"])
                || dirExists("Library/Application Support/Trae")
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
            relatives = [".claude/projects"]
        case .antigravity:
            relatives = [
                ".gemini/antigravity/brain",
                ".gemini/antigravity-cli/brain",
                ".gemini/antigravity-ide/brain"
            ]
        case .gemini:
            relatives = [".gemini/tmp"]
        case .cursor, .workbuddy, .trae:
            return false
        }

        return relatives.contains { rel in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: homeDirectory.appendingPathComponent(rel).path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    func isHookInstalled(_ agent: AgentKind) -> Bool {
        let url = configURL(for: agent)
        guard FileManager.default.fileExists(atPath: url.path),
              let root = try? loadJSONObjectIfPresent(at: url) else {
            return false
        }
        return isHookInstalled(agent, root: root)
    }

    private func isHookInstalled(_ agent: AgentKind, root: [String: Any]?) -> Bool {
        guard let root else { return false }

        if agent == .antigravity {
            if let entry = root[Self.antigravityHookKey] as? [String: Any] {
                return (entry["enabled"] as? Bool) ?? true
            }
            return containsScreenStayCommand(in: root)
        }

        return containsScreenStayCommand(in: root)
    }

    private func hasStaleExecutablePath(agent: AgentKind, root: [String: Any]?) -> Bool {
        guard let root else { return false }
        let searchScope: Any
        if agent == .antigravity, let entry = root[Self.antigravityHookKey] {
            searchScope = entry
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

    private func installGeminiStyle(into root: inout [String: Any], path: String) throws {
        let events = ["BeforeAgent", "AfterTool", "AfterAgent", "SessionEnd"]
        var hooks = try extractHooksDictionary(from: root, path: path)
        for event in events {
            let existing = try extractEventArray(from: hooks, event: event, path: path)
            var dummy = false
            var cleaned = removeScreenStayEntries(from: existing, changed: &dummy)
            let group: [String: Any] = [
                "matcher": "*",
                "hooks": [
                    [
                        "name": Self.antigravityHookKey,
                        "type": "command",
                        "command": commandString(agent: .gemini, event: event),
                        "timeout": 5000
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
        let events = ["UserPromptSubmit", "PostToolUse", "Notification", "Stop"]
        var hooks = try extractHooksDictionary(from: root, path: path)

        let usesNestedGroups = hooks.values.contains { value in
            guard let array = value as? [Any] else { return false }
            return array.contains { ($0 as? [String: Any])?["hooks"] is [Any] }
        }

        for event in events {
            let existing = try extractEventArray(from: hooks, event: event, path: path)
            var dummy = false
            var cleaned = removeScreenStayEntries(from: existing, changed: &dummy)

            if usesNestedGroups {
                let group: [String: Any] = [
                    "hooks": [
                        [
                            "type": "command",
                            "command": commandString(agent: .trae, event: event),
                            "timeout": 5
                        ]
                    ]
                ]
                cleaned.append(group)
            } else {
                let handler: [String: Any] = [
                    "name": Self.antigravityHookKey,
                    "enabled": true,
                    "type": "command",
                    "command": commandString(agent: .trae, event: event)
                ]
                cleaned.append(handler)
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
