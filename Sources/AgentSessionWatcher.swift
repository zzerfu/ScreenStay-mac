import CoreServices
import Foundation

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
    private let queue = DispatchQueue(label: "com.zzerfu.ScreenStay.session-watcher", qos: .utility)

    private var stream: FSEventStreamRef?
    private var rescanTimer: DispatchSourceTimer?
    private var watchedRootsSnapshot: [String] = []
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
            watchedRootsSnapshot = []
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
            if parsedCount >= 3 {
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
                rootPath: homeDirectory.appendingPathComponent(".gemini/tmp").path
            )
        ]
    }

    private func refreshStreamLocked() {
        let fm = FileManager.default
        var existingRoots: [String] = []
        var activeAgents = Set<AgentKind>()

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

        // Pulse-only artifacts (compressed, SQLite WAL, or Gemini JSON chat snapshots)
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

        let sessionId = stableSessionId(agent: target.agent, path: standardizedPath, root: target.rootPath)
        emit(agent: target.agent, phase: phase, sessionId: sessionId)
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
        case .gemini:
            return ext == "json" && path.contains("/chats/")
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
        return "log:\(relative)"
    }

    private func emit(agent: AgentKind, phase: AgentEventPhase, sessionId: String) {
        let packet = AgentHookPacket(
            agent: agent,
            phase: phase,
            sessionId: sessionId,
            ownerPID: 0,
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
        case .claudeCode:
            return classifyClaudeRecord(record)
        case .codex:
            return classifyCodexRecord(record)
        case .deepseekHarness:
            return classifyDeepSeekRecord(record)
        case .antigravity:
            return classifyAntigravityRecord(record)
        case .gemini, .cursor, .workbuddy, .trae:
            return nil
        }
    }

    private static func classifyClaudeRecord(_ record: [String: Any]) -> AgentEventPhase? {
        let message = record["message"] as? [String: Any]
        let type = (record["type"] as? String)?.lowercased()
        let role = ((record["role"] as? String) ?? (message?["role"] as? String))?.lowercased()
        let stopReason = ((record["stop_reason"] as? String) ?? (message?["stop_reason"] as? String))?.lowercased()

        if type == "user" || role == "user" {
            return .heartbeat
        }
        if stopReason == "tool_use" {
            return .heartbeat
        }

        let content = (record["content"] as? [[String: Any]]) ?? (message?["content"] as? [[String: Any]])
        if let content, content.contains(where: { ($0["type"] as? String)?.lowercased() == "tool_use" }) {
            return .heartbeat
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
}
