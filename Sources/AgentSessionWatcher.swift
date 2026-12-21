import AppKit
import CoreServices
import Foundation

struct TraeLogEvent: Equatable {
    let sessionId: String
    let phase: AgentEventPhase
    let timestamp: Date?
}

struct DoubaoLogEvent: Equatable {
    let sessionId: String
    let phase: AgentEventPhase
    let timestamp: Date?
}

struct GeminiLogEvent: Equatable {
    let phase: AgentEventPhase
    let timestamp: Date?
}

/// Secondary, zero-configuration signal channel that watches local agent
/// session directories via FSEvents and inspects only structural tail state.
///
/// Only structural keys (`type`, `role`, `status`, `stop_reason`, `tool_calls`)
/// are examined; prompt/response content is never stored or logged.
final class AgentSessionWatcher {
    private struct WatchTarget {
        let agent: AgentKind
        let rootPath: String
    }

    private let homeDirectory: URL
    private let isRealUserHome: Bool
    private let queue = DispatchQueue(label: "com.zzerfu.ScreenStay.session-watcher", qos: .utility)

    private var stream: FSEventStreamRef?
    private var rescanTimer: DispatchSourceTimer?
    private var watchedRootsSnapshot: [String] = []
    private var traeLogOffsets: [String: UInt64] = [:]
    private var seededTraeRoots: Set<String> = []
    private var traeVnodeWatchers: [String: DispatchSourceFileSystemObject] = [:]
    private static let maxTraeVnodeWatchers = 16
    private var doubaoLogOffsets: [String: UInt64] = [:]
    private var seededDoubaoRoots: Set<String> = []
    private var doubaoVnodeWatchers: [String: DispatchSourceFileSystemObject] = [:]
    private var terminatedDoubaoTasks: [String: Date] = [:]
    private static let maxDoubaoVnodeWatchers = 4
    private var geminiLogOffsets: [String: UInt64] = [:]
    private var seededGeminiRoots: Set<String> = []
    private var geminiVnodeWatchers: [String: DispatchSourceFileSystemObject] = [:]
    private var geminiLocalTaskActive = false
    private static let maxGeminiVnodeWatchers = 4
    private static let geminiSessionId = "log:gemini-local"
    private var running = false

    var onEvent: ((AgentHookPacket) -> Void)?
    var shouldSkipAgent: ((AgentKind) -> Bool)?

    private let watchedAgentsLock = NSLock()
    private var watchedAgentsStorage: Set<AgentKind> = []

    var watchedAgents: Set<AgentKind> {
        watchedAgentsLock.lock()
        defer { watchedAgentsLock.unlock() }
        return watchedAgentsStorage
    }

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
        self.isRealUserHome = homeDirectory.resolvingSymlinksInPath().standardizedFileURL.path
            == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
    }

    deinit {
        stop()
    }

    func start() {
        queue.sync {
            guard !running else { return }
            running = true
            refreshStreamLocked()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 60, repeating: 60)
            timer.setEventHandler { [weak self] in
                self?.refreshStreamLocked()
            }
            timer.resume()
            rescanTimer = timer
        }
    }

    func stop() {
        queue.sync {
            running = false
            rescanTimer?.cancel()
            rescanTimer = nil
            tearDownStreamLocked()
            tearDownTraeVnodeWatchersLocked()
            tearDownDoubaoVnodeWatchersLocked()
            tearDownGeminiVnodeWatchersLocked()
            watchedRootsSnapshot = []
            traeLogOffsets.removeAll()
            seededTraeRoots.removeAll()
            doubaoLogOffsets.removeAll()
            seededDoubaoRoots.removeAll()
            terminatedDoubaoTasks.removeAll()
            geminiLogOffsets.removeAll()
            seededGeminiRoots.removeAll()
            geminiLocalTaskActive = false
            watchedAgentsLock.lock()
            watchedAgentsStorage = []
            watchedAgentsLock.unlock()
        }
    }

    /// Classifies the latest state from the tail of a `.jsonl` transcript file.
    static func classifyJSONLTail(agent: AgentKind, data: Data) -> AgentEventPhase? {
        guard !data.isEmpty,
              let text = String(data: data, encoding: .utf8) ?? decodeUTF8FromPartialTail(data) else {
            return nil
        }

        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var parsedCount = 0
        for line in lines.reversed() {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            parsedCount += 1
            if let phase = classifyRecord(agent: agent, record: json) {
                return phase
            }
            if parsedCount >= 12 {
                break
            }
        }
        return nil
    }

    // MARK: - FSEvents management

    private var candidateTargets: [WatchTarget] {
        [
            WatchTarget(
                agent: .deepseekHarness,
                rootPath: homeDirectory.appendingPathComponent(".dsh/sessions").path
            ),
            WatchTarget(
                agent: .codex,
                rootPath: homeDirectory.appendingPathComponent(".codex/sessions").path
            ),
            WatchTarget(
                agent: .claudeCode,
                rootPath: homeDirectory.appendingPathComponent(".claude/projects").path
            ),
            WatchTarget(
                agent: .claudeCode,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions").path
            ),
            WatchTarget(
                agent: .claudeCode,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/Claude-3p/local-agent-mode-sessions").path
            ),
            WatchTarget(
                agent: .claudeCode,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions").path
            ),
            WatchTarget(
                agent: .claudeCode,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/Claude-3p/claude-code-sessions").path
            ),
            WatchTarget(
                agent: .antigravity,
                rootPath: homeDirectory.appendingPathComponent(".gemini/antigravity/brain").path
            ),
            WatchTarget(
                agent: .antigravity,
                rootPath: homeDirectory.appendingPathComponent(".gemini/antigravity-cli/brain").path
            ),
            WatchTarget(
                agent: .antigravity,
                rootPath: homeDirectory.appendingPathComponent(".gemini/antigravity-ide/brain").path
            ),
            WatchTarget(
                agent: .gemini,
                rootPath: homeDirectory.appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Logs").path
            ),
            WatchTarget(
                agent: .trae,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/Trae CN/logs").path
            ),
            WatchTarget(
                agent: .trae,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/TRAE CN/logs").path
            ),
            WatchTarget(
                agent: .trae,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/TraeCN/logs").path
            ),
            WatchTarget(
                agent: .trae,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/Trae/logs").path
            ),
            WatchTarget(
                agent: .trae,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/TRAE/logs").path
            ),
            WatchTarget(
                agent: .qoder,
                rootPath: homeDirectory.appendingPathComponent(".qoder/projects").path
            ),
            WatchTarget(
                agent: .qoder,
                rootPath: homeDirectory.appendingPathComponent(".qoder-cn/projects").path
            ),
            WatchTarget(
                agent: .doubaoWork,
                rootPath: homeDirectory.appendingPathComponent("Library/Application Support/DoubaoWork/sdk_storage/log").path
            )
        ]
    }

    private func refreshStreamLocked() {
        let fm = FileManager.default
        var existingRoots: [String] = []
        var activeAgents = Set<AgentKind>()
        var newlySeededTraeRoots: [String] = []
        var newlySeededDoubaoRoots: [String] = []
        var newlySeededGeminiRoots: [String] = []

        for target in candidateTargets {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: target.rootPath, isDirectory: &isDir), isDir.boolValue {
                let resolved = URL(fileURLWithPath: target.rootPath)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                    .path
                if !existingRoots.contains(resolved) {
                    existingRoots.append(resolved)
                }
                activeAgents.insert(target.agent)
                if target.agent == .trae {
                    if !seededTraeRoots.contains(resolved) {
                        seedTraeLogFilesLocked(at: resolved)
                        seededTraeRoots.insert(resolved)
                        newlySeededTraeRoots.append(resolved)
                        syncTraeVnodeWatchersLocked(forRoot: resolved, processNewFiles: false)
                    } else {
                        syncTraeVnodeWatchersLocked(forRoot: resolved, processNewFiles: true)
                    }
                } else if target.agent == .doubaoWork {
                    if !seededDoubaoRoots.contains(resolved) {
                        seedDoubaoLogFilesLocked(at: resolved)
                        seededDoubaoRoots.insert(resolved)
                        newlySeededDoubaoRoots.append(resolved)
                        syncDoubaoVnodeWatchersLocked(forRoot: resolved, processNewFiles: false)
                    } else {
                        syncDoubaoVnodeWatchersLocked(forRoot: resolved, processNewFiles: true)
                    }
                } else if target.agent == .gemini {
                    if !seededGeminiRoots.contains(resolved) {
                        seedGeminiLogFilesLocked(at: resolved)
                        seededGeminiRoots.insert(resolved)
                        newlySeededGeminiRoots.append(resolved)
                        syncGeminiVnodeWatchersLocked(forRoot: resolved, processNewFiles: false)
                    } else {
                        syncGeminiVnodeWatchersLocked(forRoot: resolved, processNewFiles: true)
                    }
                }
            }
        }

        watchedAgentsLock.lock()
        watchedAgentsStorage = activeAgents
        watchedAgentsLock.unlock()
        guard existingRoots != watchedRootsSnapshot else { return }
        watchedRootsSnapshot = existingRoots
        tearDownStreamLocked()

        guard running, !existingRoots.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<AgentSessionWatcher>.fromOpaque(info).takeUnretainedValue()
            guard let paths = unsafeBitCast(eventPaths, to: CFArray.self) as? [String] else {
                return
            }
            let count = min(numEvents, paths.count)
            for idx in 0..<count {
                watcher.handleEvent(path: paths[idx], flags: eventFlags[idx])
            }
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            existingRoots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            stream = created
            if isRealUserHome, !newlySeededTraeRoots.isEmpty, shouldSkipAgent?(.trae) != true {
                catchUpRecentTraeSessionsLocked(forRoots: newlySeededTraeRoots)
            }
            if isRealUserHome, !newlySeededDoubaoRoots.isEmpty, shouldSkipAgent?(.doubaoWork) != true {
                catchUpRecentDoubaoSessionsLocked(forRoots: newlySeededDoubaoRoots)
            }
            if isRealUserHome, !newlySeededGeminiRoots.isEmpty, shouldSkipAgent?(.gemini) != true {
                catchUpRecentGeminiSessionsLocked(forRoots: newlySeededGeminiRoots)
            }
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    private func tearDownStreamLocked() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func handleEvent(path: String, flags: FSEventStreamEventFlags) {
        guard running else { return }
        let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        if (flags & dirFlag) != 0 {
            return
        }

        let standardizedPath = URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        guard let target = matchTarget(for: standardizedPath) else { return }
        if shouldSkipAgent?(target.agent) == true {
            return
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardizedPath, isDirectory: &isDir),
              !isDir.boolValue else {
            return
        }

        let url = URL(fileURLWithPath: standardizedPath)
        let filename = url.lastPathComponent
        let ext = url.pathExtension.lowercased()

        if target.agent == .trae {
            if filename == "renderer.log" {
                attachTraeVnodeWatcherLocked(path: standardizedPath, rootPath: target.rootPath)
                handleTraeRendererLogEvent(url: url, standardizedPath: standardizedPath, rootPath: target.rootPath)
            }
            return
        }

        if target.agent == .doubaoWork {
            let resolvedRoot = URL(fileURLWithPath: target.rootPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if url.deletingLastPathComponent().path == resolvedRoot,
               filename.hasPrefix("saman_frontend_"),
               ext == "log" {
                attachDoubaoVnodeWatcherLocked(path: standardizedPath, rootPath: resolvedRoot)
                handleDoubaoFrontendLogEvent(url: url, standardizedPath: standardizedPath, rootPath: resolvedRoot)
            }
            return
        }

        if target.agent == .gemini {
            let resolvedRoot = URL(fileURLWithPath: target.rootPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if url.deletingLastPathComponent().path == resolvedRoot,
               filename.hasPrefix("diagnostic"),
               ext == "log" {
                attachGeminiVnodeWatcherLocked(path: standardizedPath, rootPath: resolvedRoot)
                handleGeminiDiagnosticLogEvent(url: url, standardizedPath: standardizedPath, rootPath: resolvedRoot)
            }
            return
        }

        if target.agent == .claudeCode,
           standardizedPath.contains("/skills-plugin/") || standardizedPath.contains("/plugin-cache/") {
            return
        }

        // Pulse-only artifacts (compressed or SQLite WAL)
        if isPulseArtifact(agent: target.agent, path: standardizedPath, filename: filename, ext: ext) {
            let sessionId = "pulse:\(stableSessionId(agent: target.agent, path: standardizedPath, root: target.rootPath))"
            emit(agent: target.agent, phase: .heartbeat, sessionId: sessionId)
            return
        }

        guard ext == "jsonl" else { return }
        if target.agent == .antigravity && filename != "transcript.jsonl" {
            return
        }
        if target.agent == .codex && filename == "session_index.jsonl" {
            return
        }

        guard let tailData = readTail(of: url, maxBytes: 16 * 1024),
              let phase = Self.classifyJSONLTail(agent: target.agent, data: tailData) else {
            return
        }

        let ownerPID: Int32
        if target.agent == .claudeCode, target.rootPath.contains("Library/Application Support/Claude") {
            ownerPID = runningClaudeDesktopPID()
        } else if target.agent == .qoder {
            ownerPID = runningQoderPID(forRoot: target.rootPath)
        } else {
            ownerPID = 0
        }

        let sessionId = stableSessionId(agent: target.agent, path: standardizedPath, root: target.rootPath)
        emit(agent: target.agent, phase: phase, sessionId: sessionId, ownerPID: ownerPID)
    }

    private func matchTarget(for path: String) -> WatchTarget? {
        for target in candidateTargets {
            let root = URL(fileURLWithPath: target.rootPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if path == root || path.hasPrefix(root + "/") {
                return target
            }
        }
        return nil
    }

    private func isPulseArtifact(
        agent: AgentKind,
        path: String,
        filename: String,
        ext: String
    ) -> Bool {
        switch agent {
        case .deepseekHarness:
            return ext == "zstd"
                || filename.hasSuffix(".sqlite-wal")
                || filename.hasSuffix(".db-wal")
        default:
            return false
        }
    }

    private func stableSessionId(agent: AgentKind, path: String, root: String) -> String {
        let resolvedRoot = URL(fileURLWithPath: root)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        var relative = path
        if path.hasPrefix(resolvedRoot + "/") {
            relative = String(path.dropFirst(resolvedRoot.count + 1))
        }
        if agent == .antigravity, let firstComponent = relative.split(separator: "/").first {
            return "log:\(firstComponent)"
        }
        if agent == .claudeCode, resolvedRoot.hasSuffix("/local-agent-mode-sessions") {
            let parts = relative.split(separator: "/")
            if parts.count >= 3 {
                return "log:claude-desktop:\(parts[0])/\(parts[1])/\(parts[2])"
            }
        }
        return "log:\(relative)"
    }

    private func emit(agent: AgentKind, phase: AgentEventPhase, sessionId: String, ownerPID: Int32 = 0) {
        let packet = AgentHookPacket(
            agent: agent,
            phase: phase,
            sessionId: sessionId,
            ownerPID: ownerPID,
            fullyIdle: nil,
            timestamp: Date().timeIntervalSince1970
        )
        onEvent?(packet)
    }

    private func readTail(of url: URL, maxBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let endOffset = try? handle.seekToEnd() else {
            return nil
        }
        let startOffset = endOffset > UInt64(maxBytes) ? endOffset - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: startOffset)
        return try? handle.read(upToCount: maxBytes)
    }

    // MARK: - Tail classification

    private static func decodeUTF8FromPartialTail(_ data: Data) -> String? {
        // Slicing a file mid-UTF-8 multibyte character can fail strict UTF-8 decoding
        // at the leading bytes; drop up to 3 leading bytes to realign.
        for offset in 1...min(3, data.count) {
            if let text = String(data: data.dropFirst(offset), encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    private static func classifyRecord(agent: AgentKind, record: [String: Any]) -> AgentEventPhase? {
        switch agent {
        case .claudeCode, .qoder:
            return classifyClaudeRecord(record)
        case .codex:
            return classifyCodexRecord(record)
        case .deepseekHarness:
            return classifyDeepSeekRecord(record)
        case .antigravity:
            return classifyAntigravityRecord(record)
        case .cursor, .workbuddy, .trae, .gemini, .doubaoWork, .zcode:
            return nil
        }
    }

    private static func classifyClaudeRecord(_ record: [String: Any]) -> AgentEventPhase? {
        let message = record["message"] as? [String: Any]
        let type = (record["type"] as? String)?.lowercased()
        let subtype = (record["subtype"] as? String)?.lowercased()
        let role = ((record["role"] as? String) ?? (message?["role"] as? String))?.lowercased()
        let stopReason = ((record["stop_reason"] as? String) ?? (message?["stop_reason"] as? String))?.lowercased()

        if type == "command_lifecycle" {
            let state = (record["state"] as? String)?.lowercased()
            switch state {
            case "queued", "started", "running":
                return .heartbeat
            case "completed", "failed", "cancelled", "canceled", "aborted", "stopped", "error":
                return .stop
            default:
                return nil
            }
        }

        if type == "result" {
            let terminalReason = (record["terminal_reason"] as? String)?.lowercased()
            if subtype == "success"
                || stopReason == "end_turn"
                || stopReason == "stop_sequence"
                || terminalReason == "completed"
                || terminalReason == "aborted"
                || terminalReason == "cancelled"
                || terminalReason == "canceled"
                || terminalReason == "error"
                || terminalReason == "max_tokens"
                || boolValue(record["is_error"]) == true {
                return .stop
            }
            return nil
        }

        if type == "system" {
            if subtype == "init" {
                return .heartbeat
            }
            if subtype == "status" {
                let status = (record["status"] as? String)?.lowercased()
                switch status {
                case "requesting", "thinking", "running", "streaming":
                    return .heartbeat
                case "idle", "completed", "stopped", "error":
                    return .stop
                default:
                    return nil
                }
            }
            return nil
        }

        if type == "user" || role == "user" {
            return .heartbeat
        }
        if stopReason == "tool_use" {
            return .heartbeat
        }

        let content = (record["content"] as? [[String: Any]]) ?? (message?["content"] as? [[String: Any]])
        if let content {
            if content.contains(where: { ($0["type"] as? String)?.lowercased() == "tool_use" }) {
                return .heartbeat
            }
            if (type == "assistant" || role == "assistant"),
               stopReason == nil,
               content.contains(where: { ($0["type"] as? String)?.lowercased() == "thinking" }) {
                return .heartbeat
            }
        }

        if (type == "assistant" || role == "assistant"),
           stopReason == "end_turn" || stopReason == "stop_sequence" {
            return .stop
        }

        return nil
    }

    private static func classifyCodexRecord(_ record: [String: Any]) -> AgentEventPhase? {
        let payload = record["payload"] as? [String: Any]
        let topType = (record["type"] as? String)?.lowercased()
        let payloadType = (payload?["type"] as? String)?.lowercased()
        let role = ((record["role"] as? String) ?? (payload?["role"] as? String))?.lowercased()

        let activeTypes: Set<String> = [
            "user_message",
            "turn_started",
            "task_started",
            "function_call",
            "function_call_output",
            "custom_tool_call",
            "custom_tool_call_output",
            "reasoning"
        ]
        let stopTypes: Set<String> = [
            "task_complete",
            "turn_complete",
            "turn_aborted",
            "agent_turn_complete"
        ]

        if let topType, stopTypes.contains(topType) {
            return .stop
        }
        if let payloadType, stopTypes.contains(payloadType) {
            return .stop
        }

        if let topType, activeTypes.contains(topType) {
            return .heartbeat
        }
        if let payloadType, activeTypes.contains(payloadType) {
            return .heartbeat
        }
        if topType == "response_item", role == "user" {
            return .heartbeat
        }
        if role == "user" {
            return .heartbeat
        }

        return nil
    }

    private static func classifyDeepSeekRecord(_ record: [String: Any]) -> AgentEventPhase? {
        let type = (record["type"] as? String)?.lowercased()
        guard let type else { return nil }

        let activeTypes: Set<String> = [
            "turn/start",
            "turn_start",
            "user",
            "tool_call",
            "tool_result",
            "tools/pre-execute",
            "tools/post-execute"
        ]
        let stopTypes: Set<String> = [
            "turn/end",
            "turn_end",
            "turn_complete",
            "session/end"
        ]

        if activeTypes.contains(type) {
            return .heartbeat
        }
        if stopTypes.contains(type) {
            return .stop
        }
        return nil
    }

    private static func classifyAntigravityRecord(_ record: [String: Any]) -> AgentEventPhase? {
        let type = (record["type"] as? String)?.uppercased()
        guard let type else { return nil }

        if type == "USER_INPUT" || type == "TOOL_CALL" || type == "TOOL_RESPONSE" {
            return .heartbeat
        }

        if type == "PLANNER_RESPONSE" {
            let status = (record["status"] as? String)?.uppercased()
            let toolCalls = record["tool_calls"] as? [Any]
            let hasToolCalls = (toolCalls?.isEmpty == false)
            if status != "DONE" || hasToolCalls {
                return .heartbeat
            }
            return .stop
        }

        return nil
    }

    // MARK: - Trae / Trae CN renderer.log monitoring

    private static let timestampFormatterLock = NSLock()
    private static let iso8601FractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let iso8601BasicFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let traeFixedPhaseMarkers: [(marker: String, phase: AgentEventPhase)] = [
        ("[StreamDomainService] Stream started", .start),
        ("[stream-diagnostics][context] startStream completed", .start),
        ("[stream-diagnostics][subscription] resumeStreaming completed", .start),
        ("[PlanItemHandler] New plan item created", .heartbeat),
        ("[QueuingHandler] Queuing event", .heartbeat),
        ("[QueuingHandler] Queue ended", .heartbeat),
        ("[StreamDomainService] Stream finalized", .stop),
        ("[StreamDomainService] Stream completed", .stop),
        ("[StreamDomainService] Stream cancelled", .stop),
        ("[stream-diagnostics][context] finalizeStream completed", .stop),
        ("[stream-diagnostics][context] finalizeStreamWithError", .stop),
        ("[stream-diagnostics][done] done received", .stop),
        ("[stream-diagnostics][done] done finalized stream", .stop),
        ("[stream-diagnostics][transport-end] onCancel reached core", .stop),
        ("[stream-diagnostics][transport-end] local reply terminal written", .stop)
    ]

    private static let traeStatusFieldMarkers: [(marker: String, key: String)] = [
        ("[SessionStatusTrace] Session status changed:", "nextStatus"),
        ("[SessionStatusTrace] Received session status update from stream:", "newStatus"),
        ("[stream-diagnostics][realtime] handleSessionUpdated received", "incomingStatus")
    ]

    private func enumerateTraeRendererLogPaths(underRoot rootPath: String) -> [String] {
        let fm = FileManager.default
        guard let sessionEntries = try? fm.contentsOfDirectory(atPath: rootPath) else {
            return []
        }

        var discovered: [String] = []
        var seen = Set<String>()

        func appendIfRendererLog(_ candidatePath: String) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidatePath, isDirectory: &isDir), !isDir.boolValue else {
                return
            }
            let standardized = URL(fileURLWithPath: candidatePath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if seen.insert(standardized).inserted {
                discovered.append(standardized)
            }
        }

        for entry in sessionEntries where !entry.hasPrefix(".") {
            let level1Path = (rootPath as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: level1Path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            appendIfRendererLog((level1Path as NSString).appendingPathComponent("renderer.log"))

            guard let windowEntries = try? fm.contentsOfDirectory(atPath: level1Path) else {
                continue
            }
            for subEntry in windowEntries where !subEntry.hasPrefix(".") {
                let level2Path = (level1Path as NSString).appendingPathComponent(subEntry)
                var subIsDir: ObjCBool = false
                guard fm.fileExists(atPath: level2Path, isDirectory: &subIsDir), subIsDir.boolValue else {
                    continue
                }
                appendIfRendererLog((level2Path as NSString).appendingPathComponent("renderer.log"))
            }
        }

        return discovered
    }

    private func fileSize(atPath path: String) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let number = attrs[.size] as? NSNumber else {
            return nil
        }
        return number.uint64Value
    }

    private func seedTraeLogFilesLocked(at resolvedRoot: String) {
        for logPath in enumerateTraeRendererLogPaths(underRoot: resolvedRoot) where traeLogOffsets[logPath] == nil {
            traeLogOffsets[logPath] = fileSize(atPath: logPath) ?? 0
        }
    }

    private func tearDownTraeVnodeWatchersLocked() {
        for source in traeVnodeWatchers.values {
            source.cancel()
        }
        traeVnodeWatchers.removeAll()
    }

    private func fileModificationDate(atPath path: String) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return nil
        }
        return attrs[.modificationDate] as? Date
    }

    private func attachTraeVnodeWatcherLocked(path standardizedPath: String, rootPath: String) {
        guard running, traeVnodeWatchers[standardizedPath] == nil else { return }

        if traeVnodeWatchers.count >= Self.maxTraeVnodeWatchers {
            let oldestPath = traeVnodeWatchers.keys.min { lhs, rhs in
                let lhsDate = fileModificationDate(atPath: lhs) ?? .distantPast
                let rhsDate = fileModificationDate(atPath: rhs) ?? .distantPast
                return lhsDate < rhsDate
            }
            if let oldestPath {
                traeVnodeWatchers.removeValue(forKey: oldestPath)?.cancel()
            }
        }

        let fd = Darwin.open(standardizedPath, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, self.running, let activeSource = self.traeVnodeWatchers[standardizedPath] else {
                return
            }
            let flags = activeSource.data
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                self.traeVnodeWatchers.removeValue(forKey: standardizedPath)?.cancel()
                if FileManager.default.fileExists(atPath: standardizedPath) {
                    self.attachTraeVnodeWatcherLocked(path: standardizedPath, rootPath: rootPath)
                    if self.shouldSkipAgent?(.trae) != true {
                        self.handleTraeRendererLogEvent(
                            url: URL(fileURLWithPath: standardizedPath),
                            standardizedPath: standardizedPath,
                            rootPath: rootPath
                        )
                    }
                } else {
                    self.traeLogOffsets.removeValue(forKey: standardizedPath)
                }
            } else {
                guard self.shouldSkipAgent?(.trae) != true else { return }
                self.handleTraeRendererLogEvent(
                    url: URL(fileURLWithPath: standardizedPath),
                    standardizedPath: standardizedPath,
                    rootPath: rootPath
                )
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        traeVnodeWatchers[standardizedPath] = source
        source.resume()
    }

    private func syncTraeVnodeWatchersLocked(forRoot resolvedRoot: String, processNewFiles: Bool) {
        let logPaths = enumerateTraeRendererLogPaths(underRoot: resolvedRoot)
        guard !logPaths.isEmpty else { return }

        let newestPaths = logPaths.sorted { lhs, rhs in
            let lhsDate = fileModificationDate(atPath: lhs) ?? .distantPast
            let rhsDate = fileModificationDate(atPath: rhs) ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs < rhs
        }.prefix(Self.maxTraeVnodeWatchers)

        for logPath in newestPaths {
            attachTraeVnodeWatcherLocked(path: logPath, rootPath: resolvedRoot)
            if processNewFiles,
               traeLogOffsets[logPath] == nil,
               shouldSkipAgent?(.trae) != true {
                handleTraeRendererLogEvent(
                    url: URL(fileURLWithPath: logPath),
                    standardizedPath: logPath,
                    rootPath: resolvedRoot
                )
            }
        }
    }

    private func catchUpRecentTraeSessionsLocked(forRoots roots: [String]) {
        let now = Date()
        let lookbackWindow: TimeInterval = 1200
        let maxCatchUpTailBytes = 128 * 1024

        for root in roots {
            let ownerPID = runningTraePID(forRoot: root)
            guard ownerPID > 1 else { continue }

            let fm = FileManager.default
            var recentFiles: [(path: String, mtime: Date)] = []
            for logPath in enumerateTraeRendererLogPaths(underRoot: root) {
                guard let attrs = try? fm.attributesOfItem(atPath: logPath),
                      let mtime = attrs[.modificationDate] as? Date,
                      now.timeIntervalSince(mtime) <= lookbackWindow else {
                    continue
                }
                recentFiles.append((path: logPath, mtime: mtime))
            }

            recentFiles.sort {
                if $0.mtime != $1.mtime {
                    return $0.mtime < $1.mtime
                }
                return $0.path < $1.path
            }

            var latestBySession: [String: TraeLogEvent] = [:]
            for file in recentFiles {
                let url = URL(fileURLWithPath: file.path)
                guard let tailData = readTail(of: url, maxBytes: maxCatchUpTailBytes), !tailData.isEmpty else {
                    continue
                }
                guard let decoded = String(data: tailData, encoding: .utf8) ?? Self.decodeUTF8FromPartialTail(tailData) else {
                    continue
                }
                let text: String
                if (fileSize(atPath: file.path) ?? 0) > UInt64(maxCatchUpTailBytes),
                   let firstNewline = decoded.firstIndex(of: "\n") {
                    text = String(decoded[decoded.index(after: firstNewline)...])
                } else {
                    text = decoded
                }

                for event in Self.parseTraeRendererLogChunk(text) {
                    latestBySession[event.sessionId] = event
                }
            }

            for (sessionId, event) in latestBySession {
                guard event.phase != .stop else { continue }
                if let ts = event.timestamp, now.timeIntervalSince(ts) > lookbackWindow {
                    continue
                }
                emit(agent: .trae, phase: event.phase, sessionId: "log:\(sessionId)", ownerPID: ownerPID)
            }
        }
    }

    private func readIncrementalLogText(
        url: URL,
        standardizedPath: String,
        offsets: inout [String: UInt64]
    ) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let endOffset = try? handle.seekToEnd() else {
            return nil
        }

        let previousOffset = offsets[standardizedPath]
        var startOffset: UInt64
        if let previousOffset {
            // Reset to 0 if the log was truncated/rotated; otherwise read only newly appended bytes.
            startOffset = endOffset < previousOffset ? 0 : previousOffset
        } else {
            // A brand new log created after FSEvents started contains live activity from offset 0.
            startOffset = 0
        }

        if endOffset <= startOffset {
            offsets[standardizedPath] = endOffset
            return nil
        }

        let maxIncrementalBytes: UInt64 = 512 * 1024
        if endOffset - startOffset > maxIncrementalBytes {
            startOffset = endOffset - maxIncrementalBytes
        }

        try? handle.seek(toOffset: startOffset)
        guard let chunkData = try? handle.read(upToCount: Int(endOffset - startOffset)), !chunkData.isEmpty else {
            offsets[standardizedPath] = endOffset
            return nil
        }

        let completeData: Data
        if chunkData.last == 0x0A {
            completeData = chunkData
            offsets[standardizedPath] = endOffset
        } else if let lastNewline = chunkData.lastIndex(of: 0x0A) {
            completeData = Data(chunkData[...lastNewline])
            offsets[standardizedPath] = startOffset + UInt64(lastNewline + 1)
        } else if chunkData.count >= 64 * 1024 {
            completeData = chunkData
            offsets[standardizedPath] = endOffset
        } else {
            // Wait for the trailing newline before advancing the offset on a partial write.
            offsets[standardizedPath] = startOffset
            return nil
        }

        return String(data: completeData, encoding: .utf8) ?? Self.decodeUTF8FromPartialTail(completeData)
    }

    private func handleTraeRendererLogEvent(url: URL, standardizedPath: String, rootPath: String) {
        guard let text = readIncrementalLogText(
            url: url,
            standardizedPath: standardizedPath,
            offsets: &traeLogOffsets
        ) else {
            return
        }

        let events = Self.parseTraeRendererLogChunk(text)
        guard !events.isEmpty else { return }

        let ownerPID = runningTraePID(forRoot: rootPath)
        var lastEmittedBySession: [String: AgentEventPhase] = [:]
        for event in events {
            if lastEmittedBySession[event.sessionId] == event.phase {
                continue
            }
            lastEmittedBySession[event.sessionId] = event.phase
            emit(agent: .trae, phase: event.phase, sessionId: "log:\(event.sessionId)", ownerPID: ownerPID)
        }
    }

    private func runningClaudeDesktopPID() -> Int32 {
        guard isRealUserHome else { return 0 }
        let runningApps = NSWorkspace.shared.runningApplications
        if let app = runningApps.first(where: {
            $0.bundleIdentifier?.lowercased() == "com.anthropic.claudefordesktop"
                && !$0.isTerminated
                && $0.processIdentifier > 1
        }) {
            return app.processIdentifier
        }
        if let app = runningApps.first(where: {
            ($0.localizedName ?? "").lowercased() == "claude"
                && !$0.isTerminated
                && $0.processIdentifier > 1
        }) {
            return app.processIdentifier
        }
        return 0
    }

    private func runningQoderPID(forRoot rootPath: String) -> Int32 {
        guard isRealUserHome else { return 0 }

        let normalized = rootPath.lowercased()
        let wantsCN = normalized.contains("/.qoder-cn/") || normalized.hasSuffix("/.qoder-cn")
        let preferredBundleIDs = wantsCN ? ["com.qodercn.app"] : ["com.qoder.app", "com.qodercn.app"]

        let runningApps = NSWorkspace.shared.runningApplications
        for bundleID in preferredBundleIDs {
            if let app = runningApps.first(where: {
                $0.bundleIdentifier?.lowercased() == bundleID && !$0.isTerminated && $0.processIdentifier > 1
            }) {
                return app.processIdentifier
            }
        }

        for app in runningApps where !app.isTerminated && app.processIdentifier > 1 {
            let name = (app.localizedName ?? "").lowercased()
            if wantsCN {
                if name == "qoder cn" || name == "qodercn" {
                    return app.processIdentifier
                }
            } else if name == "qoder" {
                return app.processIdentifier
            }
        }

        return 0
    }

    private func runningTraePID(forRoot rootPath: String) -> Int32 {
        guard isRealUserHome else { return 0 }

        let normalized = rootPath.lowercased()
        let wantsCN = normalized.contains("/trae cn/") || normalized.contains("/traecn/")
        let preferredBundleIDs = wantsCN ? ["cn.trae.app"] : ["com.trae.app", "cn.trae.app"]

        let runningApps = NSWorkspace.shared.runningApplications
        for bundleID in preferredBundleIDs {
            if let app = runningApps.first(where: {
                $0.bundleIdentifier?.lowercased() == bundleID && !$0.isTerminated && $0.processIdentifier > 1
            }) {
                return app.processIdentifier
            }
        }

        for app in runningApps where !app.isTerminated && app.processIdentifier > 1 {
            let name = (app.localizedName ?? "").lowercased()
            if wantsCN {
                if name.contains("trae cn") || name == "traecn" {
                    return app.processIdentifier
                }
            } else if name == "trae" {
                return app.processIdentifier
            }
        }

        return 0
    }

    static func parseTraeRendererLogChunk(_ text: String) -> [TraeLogEvent] {
        var events: [TraeLogEvent] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            if let event = parseTraeRendererLogLine(String(rawLine)) {
                events.append(event)
            }
        }
        return events
    }

    static func parseTraeRendererLogLine(_ line: String) -> TraeLogEvent? {
        for entry in traeFixedPhaseMarkers {
            guard let markerRange = line.range(of: entry.marker) else { continue }
            guard let json = parseJSONObject(in: line, after: markerRange),
                  let sessionId = nonEmptyString(json["sessionId"] ?? json["chat_session_id"]) else {
                return nil
            }
            if entry.marker == "[stream-diagnostics][subscription] resumeStreaming completed",
               boolValue(json["hasContext"]) == false {
                return nil
            }
            return TraeLogEvent(
                sessionId: sessionId,
                phase: entry.phase,
                timestamp: parseLogTimestamp(from: line)
            )
        }

        for entry in traeStatusFieldMarkers {
            guard let markerRange = line.range(of: entry.marker) else { continue }
            guard let json = parseJSONObject(in: line, after: markerRange),
                  let sessionId = nonEmptyString(json["sessionId"] ?? json["chat_session_id"]),
                  let phase = classifyTraeStatus(intValue(json[entry.key])) else {
                return nil
            }
            return TraeLogEvent(
                sessionId: sessionId,
                phase: phase,
                timestamp: parseLogTimestamp(from: line)
            )
        }

        if let markerRange = line.range(of: "Handle event: session_updated") {
            guard let json = parseJSONObject(in: line, after: markerRange),
                  let sessionId = nonEmptyString(json["chat_session_id"] ?? json["sessionId"]) else {
                return nil
            }

            let phase: AgentEventPhase?
            if let taskStatus = nonEmptyString(json["assistant_task_status"])?.lowercased() {
                switch taskStatus {
                case "running":
                    phase = .heartbeat
                case "finished", "stopped", "failed", "cancelled", "canceled":
                    phase = .stop
                default:
                    phase = classifyTraeStatus(intValue(json["status"]))
                }
            } else {
                phase = classifyTraeStatus(intValue(json["status"]))
            }

            guard let phase else { return nil }
            return TraeLogEvent(
                sessionId: sessionId,
                phase: phase,
                timestamp: parseLogTimestamp(from: line)
            )
        }

        return nil
    }

    private static func classifyTraeStatus(_ status: Int?) -> AgentEventPhase? {
        guard let status else { return nil }
        switch status {
        case 2, 3:
            return .heartbeat
        case 8:
            return .waiting
        case 4, 5, 6, 7, 10:
            return .stop
        default:
            // Ignore Unknown (0), Reverting (9), and transient Pending (1) that fires at stream startup.
            return nil
        }
    }

    // MARK: - DoubaoWork (豆包工作) saman_frontend log monitoring

    private func enumerateDoubaoFrontendLogPaths(underRoot rootPath: String) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: rootPath) else {
            return []
        }

        var discovered: [String] = []
        var seen = Set<String>()
        for entry in entries where entry.hasPrefix("saman_frontend_") && entry.hasSuffix(".log") {
            let candidatePath = (rootPath as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidatePath, isDirectory: &isDir), !isDir.boolValue else {
                continue
            }
            let standardized = URL(fileURLWithPath: candidatePath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if seen.insert(standardized).inserted {
                discovered.append(standardized)
            }
        }
        return discovered
    }

    private func seedDoubaoLogFilesLocked(at resolvedRoot: String) {
        for logPath in enumerateDoubaoFrontendLogPaths(underRoot: resolvedRoot) where doubaoLogOffsets[logPath] == nil {
            doubaoLogOffsets[logPath] = fileSize(atPath: logPath) ?? 0
        }
    }

    private func tearDownDoubaoVnodeWatchersLocked() {
        for source in doubaoVnodeWatchers.values {
            source.cancel()
        }
        doubaoVnodeWatchers.removeAll()
    }

    private func attachDoubaoVnodeWatcherLocked(path standardizedPath: String, rootPath: String) {
        guard running, doubaoVnodeWatchers[standardizedPath] == nil else { return }

        if doubaoVnodeWatchers.count >= Self.maxDoubaoVnodeWatchers {
            let oldestPath = doubaoVnodeWatchers.keys.min { lhs, rhs in
                let lhsDate = fileModificationDate(atPath: lhs) ?? .distantPast
                let rhsDate = fileModificationDate(atPath: rhs) ?? .distantPast
                return lhsDate < rhsDate
            }
            if let oldestPath {
                doubaoVnodeWatchers.removeValue(forKey: oldestPath)?.cancel()
            }
        }

        let fd = Darwin.open(standardizedPath, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, self.running, let activeSource = self.doubaoVnodeWatchers[standardizedPath] else {
                return
            }
            let flags = activeSource.data
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                self.doubaoVnodeWatchers.removeValue(forKey: standardizedPath)?.cancel()
                if FileManager.default.fileExists(atPath: standardizedPath) {
                    self.attachDoubaoVnodeWatcherLocked(path: standardizedPath, rootPath: rootPath)
                    if self.shouldSkipAgent?(.doubaoWork) != true {
                        self.handleDoubaoFrontendLogEvent(
                            url: URL(fileURLWithPath: standardizedPath),
                            standardizedPath: standardizedPath,
                            rootPath: rootPath
                        )
                    }
                } else {
                    self.doubaoLogOffsets.removeValue(forKey: standardizedPath)
                }
            } else {
                guard self.shouldSkipAgent?(.doubaoWork) != true else { return }
                self.handleDoubaoFrontendLogEvent(
                    url: URL(fileURLWithPath: standardizedPath),
                    standardizedPath: standardizedPath,
                    rootPath: rootPath
                )
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        doubaoVnodeWatchers[standardizedPath] = source
        source.resume()
    }

    private func syncDoubaoVnodeWatchersLocked(forRoot resolvedRoot: String, processNewFiles: Bool) {
        let logPaths = enumerateDoubaoFrontendLogPaths(underRoot: resolvedRoot)
        guard !logPaths.isEmpty else { return }

        let newestPaths = logPaths.sorted { lhs, rhs in
            let lhsDate = fileModificationDate(atPath: lhs) ?? .distantPast
            let rhsDate = fileModificationDate(atPath: rhs) ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs < rhs
        }.prefix(Self.maxDoubaoVnodeWatchers)

        for logPath in newestPaths {
            attachDoubaoVnodeWatcherLocked(path: logPath, rootPath: resolvedRoot)
            if processNewFiles,
               doubaoLogOffsets[logPath] == nil,
               shouldSkipAgent?(.doubaoWork) != true {
                handleDoubaoFrontendLogEvent(
                    url: URL(fileURLWithPath: logPath),
                    standardizedPath: logPath,
                    rootPath: resolvedRoot
                )
            }
        }
    }

    private func catchUpRecentDoubaoSessionsLocked(forRoots roots: [String]) {
        let now = Date()
        let lookbackWindow: TimeInterval = 1200
        let maxCatchUpTailBytes = 256 * 1024

        let ownerPID = runningDoubaoWorkPID()
        guard ownerPID > 1 else { return }

        let fm = FileManager.default
        for root in roots {
            var recentFiles: [(path: String, mtime: Date)] = []
            for logPath in enumerateDoubaoFrontendLogPaths(underRoot: root) {
                guard let attrs = try? fm.attributesOfItem(atPath: logPath),
                      let mtime = attrs[.modificationDate] as? Date,
                      now.timeIntervalSince(mtime) <= lookbackWindow else {
                    continue
                }
                recentFiles.append((path: logPath, mtime: mtime))
            }

            recentFiles.sort {
                if $0.mtime != $1.mtime {
                    return $0.mtime < $1.mtime
                }
                return $0.path < $1.path
            }

            var latestBySession: [String: DoubaoLogEvent] = [:]
            var stoppedSessions = Set<String>()
            for file in recentFiles {
                let url = URL(fileURLWithPath: file.path)
                guard let tailData = readTail(of: url, maxBytes: maxCatchUpTailBytes), !tailData.isEmpty else {
                    continue
                }
                guard let decoded = String(data: tailData, encoding: .utf8) ?? Self.decodeUTF8FromPartialTail(tailData) else {
                    continue
                }
                let text: String
                if (fileSize(atPath: file.path) ?? 0) > UInt64(maxCatchUpTailBytes),
                   let firstNewline = decoded.firstIndex(of: "\n") {
                    text = String(decoded[decoded.index(after: firstNewline)...])
                } else {
                    text = decoded
                }

                for event in Self.parseDoubaoFrontendLogChunk(text) {
                    switch event.phase {
                    case .start:
                        stoppedSessions.remove(event.sessionId)
                        latestBySession[event.sessionId] = event
                    case .stop:
                        stoppedSessions.insert(event.sessionId)
                        latestBySession[event.sessionId] = event
                    case .heartbeat, .waiting, .sessionEnd:
                        if !stoppedSessions.contains(event.sessionId) {
                            latestBySession[event.sessionId] = event
                        }
                    }
                }
            }

            for (sessionId, event) in latestBySession {
                guard event.phase == .start || event.phase == .heartbeat else { continue }
                if let ts = event.timestamp, now.timeIntervalSince(ts) > lookbackWindow {
                    continue
                }
                emit(agent: .doubaoWork, phase: event.phase, sessionId: "log:\(sessionId)", ownerPID: ownerPID)
            }
        }
    }

    private func handleDoubaoFrontendLogEvent(url: URL, standardizedPath: String, rootPath: String) {
        guard let text = readIncrementalLogText(
            url: url,
            standardizedPath: standardizedPath,
            offsets: &doubaoLogOffsets
        ) else {
            return
        }

        let events = Self.parseDoubaoFrontendLogChunk(text)
        guard !events.isEmpty else { return }

        let now = Date()
        pruneTerminatedDoubaoTasksLocked(now: now)

        let ownerPID = runningDoubaoWorkPID()
        var lastEmittedBySession: [String: AgentEventPhase] = [:]
        for event in events {
            let effectivePhase: AgentEventPhase
            switch event.phase {
            case .start:
                terminatedDoubaoTasks.removeValue(forKey: event.sessionId)
                effectivePhase = .start
            case .stop:
                terminatedDoubaoTasks[event.sessionId] = now
                effectivePhase = .stop
            case .heartbeat:
                // Late in-flight tool uploads/errors can flush right after 10030/agent_finished;
                // ignore them so a finished task is never resurrected.
                guard terminatedDoubaoTasks[event.sessionId] == nil else {
                    continue
                }
                effectivePhase = .heartbeat
            case .waiting, .sessionEnd:
                effectivePhase = event.phase
            }

            if lastEmittedBySession[event.sessionId] == effectivePhase {
                continue
            }
            lastEmittedBySession[event.sessionId] = effectivePhase
            emit(agent: .doubaoWork, phase: effectivePhase, sessionId: "log:\(event.sessionId)", ownerPID: ownerPID)
        }
    }

    private func pruneTerminatedDoubaoTasksLocked(now: Date) {
        if !terminatedDoubaoTasks.isEmpty {
            terminatedDoubaoTasks = terminatedDoubaoTasks.filter { _, stoppedAt in
                now.timeIntervalSince(stoppedAt) < 3600
            }
        }
        if terminatedDoubaoTasks.count > 200 {
            let sorted = terminatedDoubaoTasks.sorted { $0.value > $1.value }.prefix(100)
            terminatedDoubaoTasks = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
    }

    private func runningDoubaoWorkPID() -> Int32 {
        guard isRealUserHome else { return 0 }
        let runningApps = NSWorkspace.shared.runningApplications
        if let app = runningApps.first(where: {
            $0.bundleIdentifier?.lowercased() == "com.work.pc.doubao"
                && !$0.isTerminated
                && $0.processIdentifier > 1
        }) {
            return app.processIdentifier
        }
        for app in runningApps where !app.isTerminated && app.processIdentifier > 1 {
            let name = (app.localizedName ?? "").lowercased()
            if name == "doubaowork" || name == "豆包工作" {
                return app.processIdentifier
            }
        }
        return 0
    }

    static func parseDoubaoFrontendLogChunk(_ text: String) -> [DoubaoLogEvent] {
        var events: [DoubaoLogEvent] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            if let event = parseDoubaoFrontendLogLine(String(rawLine)) {
                events.append(event)
            }
        }
        return events
    }

    static func parseDoubaoFrontendLogLine(_ line: String) -> DoubaoLogEvent? {
        guard line.contains("Event: ") else {
            return nil
        }

        if let markerRange = line.range(of: "Event: agent_runtime_chat_cmd_delivery ") {
            guard let json = parseDoubaoEventJSON(in: line, after: markerRange),
                  nonEmptyString(json["phase"]) == "payload_extracted",
                  let cmdType = intValue(json["cmdType"]) else {
                return nil
            }
            let ext = json["ext"] as? [String: Any]
            guard let taskId = nonEmptyString(
                json["task_id"] ?? json["agent_id"] ?? ext?["task_id"] ?? ext?["agent_id"]
            ) else {
                return nil
            }
            let phase: AgentEventPhase
            switch cmdType {
            case 10029:
                phase = .start
            case 10030:
                phase = .stop
            default:
                return nil
            }
            return DoubaoLogEvent(
                sessionId: taskId,
                phase: phase,
                timestamp: parseDoubaoTimestamp(from: line, json: json)
            )
        }

        if let markerRange = line.range(of: "Event: cua_native_tool_call_abort_summary ") {
            guard let json = parseDoubaoEventJSON(in: line, after: markerRange),
                  let agentId = nonEmptyString(json["agentId"] ?? json["agent_id"]),
                  let reason = nonEmptyString(json["reason"])?.lowercased() else {
                return nil
            }
            let terminalReasons: Set<String> = [
                "agent_finished",
                "backend_terminal",
                "user_cancel",
                "user_aborted",
                "cancelled",
                "canceled"
            ]
            guard terminalReasons.contains(reason) else {
                return nil
            }
            return DoubaoLogEvent(
                sessionId: agentId,
                phase: .stop,
                timestamp: parseDoubaoTimestamp(from: line, json: json)
            )
        }

        if let markerRange = line.range(of: "Event: agent_sandbox_toolcall_exec ") {
            guard !line.contains(":ERROR:"),
                  let json = parseDoubaoEventJSON(in: line, after: markerRange),
                  let agentId = nonEmptyString(json["agentId"] ?? json["agent_id"]),
                  let status = nonEmptyString(json["status"])?.lowercased(),
                  status == "start" || status == "success" else {
                return nil
            }
            return DoubaoLogEvent(
                sessionId: agentId,
                phase: .heartbeat,
                timestamp: parseDoubaoTimestamp(from: line, json: json)
            )
        }

        if let markerRange = line.range(of: "Event: cua_agent_tool_call_delivery ") {
            guard let json = parseDoubaoEventJSON(in: line, after: markerRange),
                  nonEmptyString(json["kind"]) == "sandbox_sse_tool_result_uploaded",
                  let agentId = nonEmptyString(json["agentId"] ?? json["agent_id"]) else {
                return nil
            }
            return DoubaoLogEvent(
                sessionId: agentId,
                phase: .heartbeat,
                timestamp: parseDoubaoTimestamp(from: line, json: json)
            )
        }

        return nil
    }

    private static func parseDoubaoEventJSON(in line: String, after markerRange: Range<String.Index>) -> [String: Any]? {
        let remainder = line[markerRange.upperBound...]
        let endBound = remainder.range(of: "\", source:")?.lowerBound ?? remainder.endIndex
        let candidate = remainder[..<endBound]
        guard let openBrace = candidate.firstIndex(of: "{"),
              let closeBrace = candidate.lastIndex(of: "}"),
              openBrace <= closeBrace else {
            return nil
        }
        let slice = candidate[openBrace...closeBrace]
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func parseDoubaoTimestamp(from line: String, json: [String: Any]) -> Date? {
        if let ms = json["receivedAtMs"] as? Double, ms > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: ms / 1000.0)
        }
        if let num = json["receivedAtMs"] as? NSNumber,
           CFGetTypeID(num) != CFBooleanGetTypeID(),
           num.doubleValue > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: num.doubleValue / 1000.0)
        }

        // Fallback: Chromium prefix "[PID:TID:MMDD/HHMMSS.ffffff:INFO:FRONTEND(0)]"
        guard line.hasPrefix("["),
              let firstColon = line.firstIndex(of: ":"),
              let secondColon = line[line.index(after: firstColon)...].firstIndex(of: ":") else {
            return nil
        }
        let afterSecondColon = line.index(after: secondColon)
        guard let thirdColon = line[afterSecondColon...].firstIndex(of: ":") else {
            return nil
        }
        let token = String(line[afterSecondColon..<thirdColon])
        let parts = token.split(separator: "/")
        guard parts.count == 2, parts[0].count == 4, parts[1].count >= 6 else {
            return nil
        }
        let mmdd = parts[0]
        let timePart = parts[1]
        guard let month = Int(mmdd.prefix(2)),
              let day = Int(mmdd.suffix(2)) else {
            return nil
        }
        let timeStr = String(timePart)
        let dotParts = timeStr.split(separator: ".")
        let hms = String(dotParts[0])
        guard hms.count == 6,
              let hour = Int(hms.prefix(2)),
              let minute = Int(hms.dropFirst(2).prefix(2)),
              let second = Int(hms.suffix(2)) else {
            return nil
        }
        let micros: Int
        if dotParts.count == 2 {
            let frac = String(dotParts[1].prefix(6)).padding(toLength: 6, withPad: "0", startingAt: 0)
            micros = Int(frac) ?? 0
        } else {
            micros = 0
        }

        let calendar = Calendar.current
        let now = Date()
        let currentYear = calendar.component(.year, from: now)
        var components = DateComponents(
            year: currentYear,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second,
            nanosecond: micros * 1000
        )
        guard var parsed = calendar.date(from: components) else {
            return nil
        }
        if parsed.timeIntervalSince(now) > 86400 {
            components.year = currentYear - 1
            if let rolledBack = calendar.date(from: components) {
                parsed = rolledBack
            }
        }
        return parsed
    }

    // MARK: - Gemini Desktop diagnostic log monitoring

    private static let geminiLocalToolMarkers: [String] = [
        "[RemoteControl] Received tool call",
        "[ClientTools] handleRobinOpRequest",
        "[ClientTools] Executing function call",
        "[ClientTools] Sending RobinOpResult",
        "[RemoteControl] Sent tool result"
    ]

    private static let geminiStopMarkers: [String] = [
        "[RemoteControl] Session complete, closing stream",
        "[RemoteControl/proactiveStream] Session ended, no reconnection needed",
        "[RemoteControl] Explicitly stopping session",
        "[RemoteControl/proactiveStream] Session cancelled or superseded",
        "isMessageTreeCompleted=true",
        "ClientGenerateResponseStream.endOfData",
        "[Stream] ProcessQuery complete"
    ]

    private static let geminiFractionalDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss.SSS"
        return formatter
    }()

    private static let geminiBasicDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private func enumerateGeminiDiagnosticLogPaths(underRoot rootPath: String) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: rootPath) else {
            return []
        }

        var discovered: [String] = []
        var seen = Set<String>()
        for entry in entries where entry.hasPrefix("diagnostic") && entry.hasSuffix(".log") {
            let candidatePath = (rootPath as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidatePath, isDirectory: &isDir), !isDir.boolValue else {
                continue
            }
            let standardized = URL(fileURLWithPath: candidatePath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            if seen.insert(standardized).inserted {
                discovered.append(standardized)
            }
        }
        return discovered
    }

    private func seedGeminiLogFilesLocked(at resolvedRoot: String) {
        for logPath in enumerateGeminiDiagnosticLogPaths(underRoot: resolvedRoot) where geminiLogOffsets[logPath] == nil {
            geminiLogOffsets[logPath] = fileSize(atPath: logPath) ?? 0
        }
    }

    private func tearDownGeminiVnodeWatchersLocked() {
        for source in geminiVnodeWatchers.values {
            source.cancel()
        }
        geminiVnodeWatchers.removeAll()
    }

    private func attachGeminiVnodeWatcherLocked(path standardizedPath: String, rootPath: String) {
        guard running, geminiVnodeWatchers[standardizedPath] == nil else { return }

        if geminiVnodeWatchers.count >= Self.maxGeminiVnodeWatchers {
            let oldestPath = geminiVnodeWatchers.keys.min { lhs, rhs in
                let lhsDate = fileModificationDate(atPath: lhs) ?? .distantPast
                let rhsDate = fileModificationDate(atPath: rhs) ?? .distantPast
                return lhsDate < rhsDate
            }
            if let oldestPath {
                geminiVnodeWatchers.removeValue(forKey: oldestPath)?.cancel()
            }
        }

        let fd = Darwin.open(standardizedPath, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, self.running, let activeSource = self.geminiVnodeWatchers[standardizedPath] else {
                return
            }
            let flags = activeSource.data
            if flags.contains(.delete) || flags.contains(.rename) || flags.contains(.revoke) {
                self.geminiVnodeWatchers.removeValue(forKey: standardizedPath)?.cancel()
                if FileManager.default.fileExists(atPath: standardizedPath) {
                    self.attachGeminiVnodeWatcherLocked(path: standardizedPath, rootPath: rootPath)
                    if self.shouldSkipAgent?(.gemini) != true {
                        self.handleGeminiDiagnosticLogEvent(
                            url: URL(fileURLWithPath: standardizedPath),
                            standardizedPath: standardizedPath,
                            rootPath: rootPath
                        )
                    }
                } else {
                    self.geminiLogOffsets.removeValue(forKey: standardizedPath)
                }
            } else {
                guard self.shouldSkipAgent?(.gemini) != true else { return }
                self.handleGeminiDiagnosticLogEvent(
                    url: URL(fileURLWithPath: standardizedPath),
                    standardizedPath: standardizedPath,
                    rootPath: rootPath
                )
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        geminiVnodeWatchers[standardizedPath] = source
        source.resume()
    }

    private func syncGeminiVnodeWatchersLocked(forRoot resolvedRoot: String, processNewFiles: Bool) {
        let logPaths = enumerateGeminiDiagnosticLogPaths(underRoot: resolvedRoot)
        guard !logPaths.isEmpty else { return }

        let newestPaths = logPaths.sorted { lhs, rhs in
            let lhsDate = fileModificationDate(atPath: lhs) ?? .distantPast
            let rhsDate = fileModificationDate(atPath: rhs) ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs < rhs
        }.prefix(Self.maxGeminiVnodeWatchers)

        for logPath in newestPaths {
            attachGeminiVnodeWatcherLocked(path: logPath, rootPath: resolvedRoot)
            if processNewFiles,
               geminiLogOffsets[logPath] == nil,
               shouldSkipAgent?(.gemini) != true {
                handleGeminiDiagnosticLogEvent(
                    url: URL(fileURLWithPath: logPath),
                    standardizedPath: logPath,
                    rootPath: resolvedRoot
                )
            }
        }
    }

    private func catchUpRecentGeminiSessionsLocked(forRoots roots: [String]) {
        let now = Date()
        let lookbackWindow: TimeInterval = 1200
        let maxCatchUpTailBytes = 256 * 1024

        let ownerPID = runningGeminiDesktopPID()
        guard ownerPID > 1 else { return }

        let fm = FileManager.default
        for root in roots {
            var recentFiles: [(path: String, mtime: Date)] = []
            for logPath in enumerateGeminiDiagnosticLogPaths(underRoot: root) {
                guard let attrs = try? fm.attributesOfItem(atPath: logPath),
                      let mtime = attrs[.modificationDate] as? Date,
                      now.timeIntervalSince(mtime) <= lookbackWindow else {
                    continue
                }
                recentFiles.append((path: logPath, mtime: mtime))
            }

            recentFiles.sort {
                if $0.mtime != $1.mtime {
                    return $0.mtime < $1.mtime
                }
                return $0.path < $1.path
            }

            var localActive = false
            var lastActiveEvent: GeminiLogEvent?
            for file in recentFiles {
                let url = URL(fileURLWithPath: file.path)
                guard let tailData = readTail(of: url, maxBytes: maxCatchUpTailBytes), !tailData.isEmpty else {
                    continue
                }
                guard let decoded = String(data: tailData, encoding: .utf8) ?? Self.decodeUTF8FromPartialTail(tailData) else {
                    continue
                }
                let text: String
                if (fileSize(atPath: file.path) ?? 0) > UInt64(maxCatchUpTailBytes),
                   let firstNewline = decoded.firstIndex(of: "\n") {
                    text = String(decoded[decoded.index(after: firstNewline)...])
                } else {
                    text = decoded
                }

                for event in Self.parseGeminiDiagnosticLogChunk(text) {
                    switch event.phase {
                    case .start, .heartbeat:
                        localActive = true
                        lastActiveEvent = event
                    case .stop, .sessionEnd:
                        localActive = false
                        lastActiveEvent = nil
                    case .waiting:
                        break
                    }
                }
            }

            if localActive, let event = lastActiveEvent {
                if let ts = event.timestamp, now.timeIntervalSince(ts) > lookbackWindow {
                    continue
                }
                geminiLocalTaskActive = true
                emit(agent: .gemini, phase: .start, sessionId: Self.geminiSessionId, ownerPID: ownerPID)
            }
        }
    }

    private func handleGeminiDiagnosticLogEvent(url: URL, standardizedPath: String, rootPath: String) {
        guard let text = readIncrementalLogText(
            url: url,
            standardizedPath: standardizedPath,
            offsets: &geminiLogOffsets
        ) else {
            return
        }

        let events = Self.parseGeminiDiagnosticLogChunk(text)
        guard !events.isEmpty else { return }

        let ownerPID = runningGeminiDesktopPID()
        var lastEmittedPhase: AgentEventPhase?
        for event in events {
            let effectivePhase: AgentEventPhase
            switch event.phase {
            case .start, .heartbeat:
                if !geminiLocalTaskActive {
                    geminiLocalTaskActive = true
                    effectivePhase = .start
                } else {
                    effectivePhase = .heartbeat
                }
            case .stop, .sessionEnd:
                // Only emit stop when a local tool task was active so pure cloud chat is ignored.
                guard geminiLocalTaskActive else {
                    continue
                }
                geminiLocalTaskActive = false
                effectivePhase = .stop
            case .waiting:
                guard geminiLocalTaskActive else {
                    continue
                }
                effectivePhase = .waiting
            }

            if lastEmittedPhase == effectivePhase {
                continue
            }
            lastEmittedPhase = effectivePhase
            emit(agent: .gemini, phase: effectivePhase, sessionId: Self.geminiSessionId, ownerPID: ownerPID)
        }
    }

    private func runningGeminiDesktopPID() -> Int32 {
        guard isRealUserHome else { return 0 }
        let runningApps = NSWorkspace.shared.runningApplications
        if let app = runningApps.first(where: {
            $0.bundleIdentifier?.lowercased() == "com.google.geminimacos"
                && !$0.isTerminated
                && $0.processIdentifier > 1
        }) {
            return app.processIdentifier
        }
        if let app = runningApps.first(where: {
            ($0.localizedName ?? "").lowercased() == "gemini"
                && !$0.isTerminated
                && $0.processIdentifier > 1
        }) {
            return app.processIdentifier
        }
        return 0
    }

    static func parseGeminiDiagnosticLogChunk(_ text: String) -> [GeminiLogEvent] {
        var events: [GeminiLogEvent] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            if let event = parseGeminiDiagnosticLogLine(String(rawLine)) {
                events.append(event)
            }
        }
        return events
    }

    static func parseGeminiDiagnosticLogLine(_ line: String) -> GeminiLogEvent? {
        if geminiLocalToolMarkers.contains(where: { line.contains($0) }) {
            return GeminiLogEvent(
                phase: .heartbeat,
                timestamp: parseGeminiTimestamp(from: line)
            )
        }
        if geminiStopMarkers.contains(where: { line.contains($0) }) {
            return GeminiLogEvent(
                phase: .stop,
                timestamp: parseGeminiTimestamp(from: line)
            )
        }
        return nil
    }

    private static func parseGeminiTimestamp(from line: String) -> Date? {
        guard let spaceIdx = line.firstIndex(of: " ") else { return nil }
        let prefix = String(line[..<spaceIdx])
        guard prefix.count >= 15 else { return nil }
        timestampFormatterLock.lock()
        defer { timestampFormatterLock.unlock() }
        return geminiFractionalDateFormatter.date(from: prefix)
            ?? geminiBasicDateFormatter.date(from: prefix)
    }

    private static func parseLogTimestamp(from line: String) -> Date? {
        guard let spaceIdx = line.firstIndex(of: " ") else { return nil }
        let prefix = String(line[..<spaceIdx])
        guard prefix.contains("T") else { return nil }
        timestampFormatterLock.lock()
        defer { timestampFormatterLock.unlock() }
        return iso8601FractionalFormatter.date(from: prefix)
            ?? iso8601BasicFormatter.date(from: prefix)
    }

    private static func parseJSONObject(in line: String, after markerRange: Range<String.Index>) -> [String: Any]? {
        guard let openBrace = line[markerRange.upperBound...].firstIndex(of: "{"),
              let closeBrace = line.lastIndex(of: "}"),
              openBrace <= closeBrace else {
            return nil
        }
        let slice = line[openBrace...closeBrace]
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        if raw is Bool {
            return nil
        }
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        if let value = raw as? Int {
            return value
        }
        if let number = raw as? NSNumber {
            return number.intValue
        }
        if let str = raw as? String {
            return Int(str)
        }
        return nil
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        if let value = raw as? Bool {
            return value
        }
        if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return nil
    }
}
