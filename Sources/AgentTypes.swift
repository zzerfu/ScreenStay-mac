import Darwin
import Foundation

enum AppVersion {
    static var shortVersion: String {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "unknown"
    }
}

/// Supported AI coding agents whose task execution keeps the screen awake.
enum AgentKind: String, CaseIterable, Codable, Hashable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case gemini = "gemini"
    case antigravity = "antigravity"
    case cursor = "cursor"
    case deepseekHarness = "deepseek-harness"
    case workbuddy = "workbuddy"
    case trae = "trae"

    var displayName: String {
        switch self {
        case .claudeCode:
            return "Claude Code"
        case .codex:
            return "Codex / ChatGPT"
        case .gemini:
            return "Gemini CLI"
        case .antigravity:
            return "Antigravity"
        case .cursor:
            return "Cursor"
        case .deepseekHarness:
            return "DeepSeek Harness"
        case .workbuddy:
            return "WorkBuddy"
        case .trae:
            return "Trae / Trae CN"
        }
    }

    var cliName: String {
        rawValue
    }

    static func parse(_ raw: String) -> AgentKind? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")

        switch normalized {
        case "claude-code", "claudecode", "claude":
            return .claudeCode
        case "codex", "chatgpt", "openai-codex", "codex-cli":
            return .codex
        case "gemini", "gemini-cli", "geminicli":
            return .gemini
        case "antigravity", "agy":
            return .antigravity
        case "cursor":
            return .cursor
        case "deepseek-harness", "deepseekharness", "deepseek", "dsh":
            return .deepseekHarness
        case "workbuddy", "work-buddy", "codebuddy":
            return .workbuddy
        case "trae", "trae-ide", "trae-cn", "traecn", "trae-cn-ide":
            return .trae
        default:
            return nil
        }
    }
}

enum AgentEventPhase: String, Codable, Equatable {
    case start
    case heartbeat
    case waiting
    case stop
    case sessionEnd
}

enum AgentSignalSource: String, Codable, Equatable {
    case hook
    case sessionLog
}

enum AgentPowerPolicy: String, CaseIterable, Codable, Equatable {
    case displayAndSystem
    case systemOnly
}

struct AgentHookPacket: Codable, Equatable {
    let agent: AgentKind
    let phase: AgentEventPhase
    let sessionId: String
    let ownerPID: Int32
    let fullyIdle: Bool?
    let timestamp: Double
}

struct AgentSessionInfo: Equatable {
    let agent: AgentKind
    let sessionId: String
    let ownerPID: Int32
    let source: AgentSignalSource
    let startedAt: Date
    let lastActivityAt: Date
    let expiresAt: Date
    let isWaitingForUser: Bool
    let pendingStopAt: Date?
}

struct AgentMonitorState: Equatable {
    var activeSessions: [AgentSessionInfo] = []

    var isActive: Bool {
        !activeSessions.isEmpty
    }

    var activeCount: Int {
        activeSessions.count
    }

    var primaryAgentName: String? {
        orderedUniqueAgentNames.first
    }

    var summaryText: String? {
        guard !activeSessions.isEmpty else { return nil }
        let names = orderedUniqueAgentNames
        guard let first = names.first else { return nil }
        if activeCount == 1 {
            return first
        }
        if names.count == 1 {
            return "\(first)（\(activeCount) 个任务）"
        }
        return "\(first) 等 \(activeCount) 个任务"
    }

    var asciiSummaryText: String? {
        guard !activeSessions.isEmpty else { return nil }
        let names = orderedUniqueAgentNames
        guard let first = names.first else { return nil }
        if activeCount == 1 {
            return first
        }
        if names.count == 1 {
            return "\(first) (\(activeCount) tasks)"
        }
        return "\(first) +\(activeCount - 1) tasks"
    }

    private var orderedUniqueAgentNames: [String] {
        let sorted = activeSessions.sorted { lhs, rhs in
            if lhs.lastActivityAt != rhs.lastActivityAt {
                return lhs.lastActivityAt > rhs.lastActivityAt
            }
            return lhs.agent.displayName < rhs.agent.displayName
        }
        var seen = Set<AgentKind>()
        var result: [String] = []
        for session in sorted where seen.insert(session.agent).inserted {
            result.append(session.agent.displayName)
        }
        return result
    }
}

enum AgentSocketConfig {
    static var directoryPath: String {
        "/tmp/screenstay-\(getuid())"
    }

    static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment["SCREENSTAY_SOCKET_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           override.utf8.count < 100 {
            return override
        }
        return "\(directoryPath)/agent.sock"
    }
}
