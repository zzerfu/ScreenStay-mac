import Darwin
import Foundation

/// Tracks active AI agent task leases from both hook datagrams and session log
/// watching, enforcing PID liveness, waiting-grace caps, stop debounce, and
/// hard TTL expiration so assertions are always returned to macOS.
final class AgentMonitor {
    private struct SessionKey: Hashable {
        let agent: AgentKind
        let sessionId: String
    }

    private let socketPath: String
    private let activeTTL: TimeInterval
    private let waitingGraceTTL: TimeInterval
    private let stopDebounce: TimeInterval
    private let logActiveTTL: TimeInterval
    private let logPulseTTL: TimeInterval
    private let maxChildExtensionCeiling: TimeInterval
    private let sweepInterval: TimeInterval
    private let hookSuppressionWindow: TimeInterval

    private let monitorQueue = DispatchQueue(label: "com.zzerfu.ScreenStay.agent-monitor", qos: .utility)
    private let stateLock = NSLock()
    private let hookTimestampLock = NSLock()

    private let sessionWatcher: AgentSessionWatcher
    private var sessions: [SessionKey: AgentSessionInfo] = [:]
    private var lastHookEventAt: [AgentKind: Date] = [:]
    private var stateStorage = AgentMonitorState()
    private var lastEmittedState = AgentMonitorState()

    private var readSource: DispatchSourceRead?
    private var sweepTimer: DispatchSourceTimer?
    private var socketCancelSemaphore: DispatchSemaphore?
    private var running = false

    private(set) var isSocketListening = false
    var onUpdate: ((AgentMonitorState) -> Void)?

    var state: AgentMonitorState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stateStorage
    }

    var watchedAgents: Set<AgentKind> {
        sessionWatcher.watchedAgents
    }

    init(
        socketPath: String = AgentSocketConfig.socketPath,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        activeTTL: TimeInterval = 300,
        waitingGraceTTL: TimeInterval = 120,
        stopDebounce: TimeInterval = 3.0,
        logActiveTTL: TimeInterval = 180,
        logPulseTTL: TimeInterval = 45,
        maxChildExtensionCeiling: TimeInterval = 3600,
        sweepInterval: TimeInterval = 2.0,
        hookSuppressionWindow: TimeInterval = 1800,
        enableSessionWatcher: Bool = true
    ) {
        self.socketPath = socketPath
        self.activeTTL = activeTTL
        self.waitingGraceTTL = waitingGraceTTL
        self.stopDebounce = stopDebounce
        self.logActiveTTL = logActiveTTL
        self.logPulseTTL = logPulseTTL
        self.maxChildExtensionCeiling = maxChildExtensionCeiling
        self.sweepInterval = sweepInterval
        self.hookSuppressionWindow = hookSuppressionWindow
        self.enableSessionWatcher = enableSessionWatcher
        self.sessionWatcher = AgentSessionWatcher(homeDirectory: homeDirectory)

        self.sessionWatcher.shouldSkipAgent = { [weak self] agent in
            self?.isSuppressedByHook(agent: agent) ?? false
        }
        self.sessionWatcher.onEvent = { [weak self] packet in
            self?.ingest(packet, source: .sessionLog)
        }
    }

    private let enableSessionWatcher: Bool

    deinit {
        stop()
    }

    func start() {
        var shouldStartWatcher = false
        monitorQueue.sync {
            guard !running else { return }
            running = true
            startSocketLocked()
            startSweepTimerLocked()
            shouldStartWatcher = enableSessionWatcher
        }
        if shouldStartWatcher {
            sessionWatcher.start()
        }
    }

    func stop() {
        sessionWatcher.stop()

        var cancelSemToWait: DispatchSemaphore?
        monitorQueue.sync {
            running = false
            sweepTimer?.cancel()
            sweepTimer = nil

            if let source = readSource {
                cancelSemToWait = socketCancelSemaphore
                readSource = nil
                socketCancelSemaphore = nil
                source.cancel()
            }

            let shouldUnlink = isSocketListening
            isSocketListening = false
            if shouldUnlink {
                Darwin.unlink(socketPath)
            }
            sessions.removeAll()
            recomputeLocked(emitAsync: true)
        }

        if let cancelSemToWait {
            _ = cancelSemToWait.wait(timeout: .now() + 1.0)
        }
    }

    func ingest(_ packet: AgentHookPacket, source: AgentSignalSource, now: Date = Date()) {
        monitorQueue.async { [weak self] in
            guard let self, self.running else { return }
            self.ingestLocked(packet, source: source, now: now)
        }
    }

    func ingestForTesting(
        _ packet: AgentHookPacket,
        source: AgentSignalSource = .hook,
        now: Date = Date()
    ) {
        monitorQueue.sync {
            ingestLocked(packet, source: source, now: now)
        }
    }

    func sweepNow(now: Date = Date()) {
        monitorQueue.sync {
            sweepLocked(now: now)
        }
    }

    // MARK: - Socket server

    private func startSocketLocked() {
        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(parentURL.path, 0o700)
        } catch {
            isSocketListening = false
            return
        }

        let pathBytes = Array(socketPath.utf8CString)
        var addr = sockaddr_un()
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            isSocketListening = false
            return
        }

        Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            isSocketListening = false
            return
        }

        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            pathBytes.withUnsafeBytes { pathRaw in
                if let dst = rawBuffer.baseAddress, let src = pathRaw.baseAddress {
                    memcpy(dst, src, pathBytes.count)
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            isSocketListening = false
            return
        }

        _ = Darwin.chmod(socketPath, 0o600)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: monitorQueue)
        let sem = DispatchSemaphore(value: 0)
        source.setEventHandler { [weak self] in
            self?.drainSocketLocked(fd: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
            sem.signal()
        }
        socketCancelSemaphore = sem
        readSource = source
        isSocketListening = true
        source.resume()
    }

    private func drainSocketLocked(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let decoder = JSONDecoder()

        while true {
            let received = Darwin.recv(fd, &buffer, buffer.count, 0)
            if received > 0 {
                let data = Data(bytes: buffer, count: received)
                if let packet = try? decoder.decode(AgentHookPacket.self, from: data) {
                    ingestLocked(packet, source: .hook, now: Date())
                }
            } else {
                break
            }
        }
    }

    private func startSweepTimerLocked() {
        let timer = DispatchSource.makeTimerSource(queue: monitorQueue)
        timer.schedule(deadline: .now() + sweepInterval, repeating: sweepInterval)
        timer.setEventHandler { [weak self] in
            self?.sweepLocked(now: Date())
        }
        sweepTimer = timer
        timer.resume()
    }

    // MARK: - Lease state machine

    private func isSuppressedByHook(agent: AgentKind) -> Bool {
        hookTimestampLock.lock()
        let last = lastHookEventAt[agent]
        hookTimestampLock.unlock()
        guard let last else { return false }
        return Date().timeIntervalSince(last) < hookSuppressionWindow
    }

    private func ingestLocked(_ packet: AgentHookPacket, source: AgentSignalSource, now: Date) {
        if source == .hook {
            hookTimestampLock.lock()
            lastHookEventAt[packet.agent] = now
            hookTimestampLock.unlock()

            // Hook signals supersede any fallback session-log leases for the same agent.
            let staleLogKeys = sessions.keys.filter { key in
                key.agent == packet.agent && sessions[key]?.source == .sessionLog
            }
            for key in staleLogKeys {
                sessions.removeValue(forKey: key)
            }
        }

        let key = SessionKey(agent: packet.agent, sessionId: packet.sessionId)

        switch packet.phase {
        case .start, .heartbeat:
            let ttl: TimeInterval
            if source == .hook {
                ttl = activeTTL
            } else if packet.sessionId.hasPrefix("pulse:") {
                ttl = logPulseTTL
            } else {
                ttl = logActiveTTL
            }

            let existing = sessions[key]
            let resolvedPID: Int32
            if packet.ownerPID > 1 {
                resolvedPID = packet.ownerPID
            } else if let existing, existing.ownerPID > 1 {
                resolvedPID = existing.ownerPID
            } else {
                resolvedPID = 0
            }

            sessions[key] = AgentSessionInfo(
                agent: packet.agent,
                sessionId: packet.sessionId,
                ownerPID: resolvedPID,
                source: source,
                startedAt: existing?.startedAt ?? now,
                lastActivityAt: now,
                expiresAt: now.addingTimeInterval(ttl),
                isWaitingForUser: false,
                pendingStopAt: nil
            )

        case .waiting:
            guard let existing = sessions[key] else {
                return
            }
            sessions[key] = AgentSessionInfo(
                agent: existing.agent,
                sessionId: existing.sessionId,
                ownerPID: existing.ownerPID,
                source: existing.source,
                startedAt: existing.startedAt,
                lastActivityAt: now,
                expiresAt: min(existing.expiresAt, now.addingTimeInterval(waitingGraceTTL)),
                isWaitingForUser: true,
                pendingStopAt: nil
            )

        case .stop:
            guard let existing = sessions[key] else {
                return
            }
            if source == .sessionLog || stopDebounce <= 0 {
                sessions.removeValue(forKey: key)
            } else {
                sessions[key] = AgentSessionInfo(
                    agent: existing.agent,
                    sessionId: existing.sessionId,
                    ownerPID: existing.ownerPID,
                    source: existing.source,
                    startedAt: existing.startedAt,
                    lastActivityAt: now,
                    expiresAt: existing.expiresAt,
                    isWaitingForUser: false,
                    pendingStopAt: now.addingTimeInterval(stopDebounce)
                )
            }

        case .sessionEnd:
            sessions.removeValue(forKey: key)
        }

        recomputeLocked(emitAsync: true)
    }

    private func sweepLocked(now: Date) {
        var updated = sessions
        var changed = false

        for (key, session) in sessions {
            if let pendingStopAt = session.pendingStopAt, now >= pendingStopAt {
                updated.removeValue(forKey: key)
                changed = true
                continue
            }

            if session.ownerPID > 1, !isProcessAlive(session.ownerPID) {
                updated.removeValue(forKey: key)
                changed = true
                continue
            }

            if now >= session.expiresAt.addingTimeInterval(-30),
               !session.isWaitingForUser,
               session.pendingStopAt == nil,
               session.ownerPID > 1,
               now.timeIntervalSince(session.startedAt) < maxChildExtensionCeiling,
               hasLiveChildProcesses(session.ownerPID) {
                let extended = AgentSessionInfo(
                    agent: session.agent,
                    sessionId: session.sessionId,
                    ownerPID: session.ownerPID,
                    source: session.source,
                    startedAt: session.startedAt,
                    lastActivityAt: session.lastActivityAt,
                    expiresAt: max(session.expiresAt, now.addingTimeInterval(120)),
                    isWaitingForUser: session.isWaitingForUser,
                    pendingStopAt: session.pendingStopAt
                )
                updated[key] = extended
                changed = true
                continue
            }

            if now >= session.expiresAt {
                updated.removeValue(forKey: key)
                changed = true
            }
        }

        if changed {
            sessions = updated
            recomputeLocked(emitAsync: true)
        }
    }

    private func recomputeLocked(emitAsync: Bool) {
        let sorted = sessions.values.sorted { lhs, rhs in
            if lhs.lastActivityAt != rhs.lastActivityAt {
                return lhs.lastActivityAt > rhs.lastActivityAt
            }
            if lhs.agent.rawValue != rhs.agent.rawValue {
                return lhs.agent.rawValue < rhs.agent.rawValue
            }
            return lhs.sessionId < rhs.sessionId
        }
        let nextState = AgentMonitorState(activeSessions: sorted)

        stateLock.lock()
        stateStorage = nextState
        stateLock.unlock()

        guard nextState != lastEmittedState else { return }
        lastEmittedState = nextState

        guard emitAsync else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onUpdate?(nextState)
        }
    }

    private func isProcessAlive(_ pid: Int32) -> Bool {
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private func hasLiveChildProcesses(_ pid: Int32) -> Bool {
        var children = [pid_t](repeating: 0, count: 16)
        let bufferSize = Int32(MemoryLayout<pid_t>.stride * children.count)
        let rc = proc_listchildpids(pid, &children, bufferSize)
        return rc > 0
    }
}
