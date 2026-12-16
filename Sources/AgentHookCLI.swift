import Darwin
import Foundation

/// Ultra-fast, non-blocking CLI entrypoint invoked by AI agent lifecycle hooks.
///
/// Runs before NSApplication initialization, reads optional context JSON from
/// stdin with a tight timeout, resolves the parent agent PID, sends a single
/// UDP-style Unix datagram to ScreenStay, emits protocol-safe stdout JSON, and
/// always exits 0 so hooks never block or break the agent.
enum AgentHookCLI {
    private static let transientWrappers: Set<String> = [
        "sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh", "csh", "env", "timeout"
    ]

    static func run(arguments: [String]) -> Int32 {
        guard arguments.count >= 2,
              let agent = AgentKind.parse(arguments[0]) else {
            emitStdout(agent: nil, rawEvent: arguments.dropFirst().first ?? "")
            return 0
        }

        let rawEvent = arguments[1]
        let stdinData = readStdinSafely()

        if var phase = parsePhase(rawEvent) {
            let parsed = parseStdinPayload(stdinData)
            let ownerPID = resolveOwnerPID()
            let sessionId = parsed.sessionId ?? (ownerPID > 0 ? "pid-\(ownerPID)" : "default")

            // Antigravity invokes Stop even when background subagents/tasks are
            // still running (`fullyIdle == false`). Keep the lease active until
            // `fullyIdle` is true (or absent).
            if agent == .antigravity, phase == .stop, parsed.fullyIdle == false {
                phase = .heartbeat
            }

            let packet = AgentHookPacket(
                agent: agent,
                phase: phase,
                sessionId: sessionId,
                ownerPID: ownerPID,
                fullyIdle: parsed.fullyIdle,
                timestamp: Date().timeIntervalSince1970
            )
            sendDatagram(packet: packet, socketPath: AgentSocketConfig.socketPath)
        }

        emitStdout(agent: agent, rawEvent: rawEvent)
        return 0
    }

    static func stdoutResponse(agent: AgentKind?, rawEvent: String) -> String {
        if agent == .zcode {
            return ""
        }
        let normalized = rawEvent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if agent == .cursor, normalized == "beforesubmitprompt" || normalized == "start" {
            return "{\"continue\":true}"
        }
        return "{}"
    }

    static func parsePhase(_ rawEvent: String) -> AgentEventPhase? {
        let normalized = rawEvent
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")

        switch normalized {
        case "start",
             "userpromptsubmit",
             "beforeagent",
             "preinvocation",
             "beforesubmitprompt",
             "sessionstart":
            return .start

        case "heartbeat",
             "posttooluse",
             "posttoolusefailure",
             "pretooluse",
             "postinvocation",
             "aftertool",
             "subagentstart",
             "subagentstop",
             "premodelrequest",
             "postmodelrequest",
             "precompact",
             "postcompact":
            return .heartbeat

        case "waiting",
             "notification",
             "permissionrequest":
            return .waiting

        case "stop",
             "afteragent",
             "queryend",
             "interrupt":
            return .stop

        case "sessionend":
            return .sessionEnd

        default:
            return nil
        }
    }

    private static func emitStdout(agent: AgentKind?, rawEvent: String) {
        let response = stdoutResponse(agent: agent, rawEvent: rawEvent)
        guard !response.isEmpty else { return }
        let text = response + "\n"
        fputs(text, stdout)
        fflush(stdout)
    }

    private static func readStdinSafely() -> Data {
        guard isatty(STDIN_FILENO) == 0 else { return Data() }

        let maxBytes = 256 * 1024
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var timeoutMs: Int32 = 150

        while collected.count < maxBytes {
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, timeoutMs)
            if ready <= 0 {
                break
            }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let toRead = min(buffer.count, maxBytes - collected.count)
                let count = Darwin.read(STDIN_FILENO, &buffer, toRead)
                if count > 0 {
                    collected.append(buffer, count: count)
                    timeoutMs = 10
                    continue
                }
                break
            }
            break
        }
        return collected
    }

    private static func parseStdinPayload(_ data: Data) -> (sessionId: String?, fullyIdle: Bool?) {
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return (nil, nil)
        }

        let idKeys = [
            "session_id",
            "conversationId",
            "conversation_id",
            "thread_id",
            "turn_id",
            "sessionId"
        ]
        var resolvedSessionId: String?
        for key in idKeys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    resolvedSessionId = trimmed
                    break
                }
            }
        }

        let fullyIdle = dict["fullyIdle"] as? Bool
        return (resolvedSessionId, fullyIdle)
    }

    static func resolveOwnerPID() -> Int32 {
        var pid = getppid()
        for _ in 0..<6 {
            guard pid > 1 else { return 0 }
            let executableName = processBasename(pid: pid)?.lowercased()
            if let executableName, !transientWrappers.contains(executableName) {
                return pid
            }
            guard let parent = parentPID(of: pid), parent != pid else {
                return pid > 1 ? pid : 0
            }
            pid = parent
        }
        return pid > 1 ? pid : 0
    }

    private static func parentPID(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard rc == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    private static func processBasename(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(cString: buffer)
        return URL(fileURLWithPath: path).lastPathComponent
    }

    @discardableResult
    static func sendDatagram(packet: AgentHookPacket, socketPath: String) -> Bool {
        guard let data = try? JSONEncoder().encode(packet), !data.isEmpty else {
            return false
        }
        let pathBytes = Array(socketPath.utf8CString)
        var addr = sockaddr_un()
        let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= sunPathCapacity else {
            return false
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let currentFlags = fcntl(fd, F_GETFL, 0)
        if currentFlags >= 0 {
            _ = fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK)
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

        let sent = data.withUnsafeBytes { dataRaw -> ssize_t in
            guard let base = dataRaw.baseAddress else { return -1 }
            return withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.sendto(
                        fd,
                        base,
                        data.count,
                        0,
                        sockPtr,
                        socklen_t(MemoryLayout<sockaddr_un>.size)
                    )
                }
            }
        }
        return sent == data.count
    }
}
