import AppKit
import Foundation

enum Diagnostics {
    static func run(seconds: TimeInterval) {
        let envSocket = ProcessInfo.processInfo.environment["SCREENSTAY_SOCKET_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleID = Bundle.main.bundleIdentifier ?? "com.zzerfu.ScreenStay"
        let hasLiveApp = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != getpid() }
        let usingIsolatedSocket = (envSocket == nil || envSocket?.isEmpty == true) && hasLiveApp
        let resolvedSocketPath = usingIsolatedSocket
            ? "\(AgentSocketConfig.directoryPath)/diag-\(getpid()).sock"
            : AgentSocketConfig.socketPath

        let monitor = MediaMonitor()
        let agentMonitor = AgentMonitor(socketPath: resolvedSocketPath)
        let power = PowerController()
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(seconds)

        let nowPlayingOnly = UserDefaults.standard.object(
            forKey: "nowPlayingOnly"
        ) as? Bool ?? true
        let agentDetectionEnabled = UserDefaults.standard.object(
            forKey: "agentDetectionEnabled"
        ) as? Bool ?? true
        let rawPolicy = UserDefaults.standard.string(forKey: "agentPowerPolicy") ?? ""
        let agentPowerPolicy = AgentPowerPolicy(rawValue: rawPolicy) ?? .displayAndSystem

        monitor.nowPlayingOnly = nowPlayingOnly

        print("ScreenStay diagnostics")
        print("  nowPlaying API: \(monitor.isNowPlayingAvailable ? "available" : "unavailable")")
        print("  trigger: \(nowPlayingOnly ? "Now Playing only (strict)" : "audio + Now Playing")")
        print("  agent detection: \(agentDetectionEnabled ? "enabled (\(agentPowerPolicy.rawValue))" : "disabled")")
        print("  agent socket path: \(resolvedSocketPath)")
        if usingIsolatedSocket {
            print("  agent socket note: live ScreenStay app detected; using isolated diagnostic socket")
        }
        print("  duration: \(Int(seconds))s")
        print("  time       audio  nowPlaying  playing  agents  mode              assertion  source")
        fflush(stdout)

        func applyAndPrint(printRow: Bool) {
            let mediaState = monitor.state
            let agentState = agentMonitor.state
            let pre = KeepAwakeCoordinator.evaluate(
                enabled: true,
                nowPlayingOnly: nowPlayingOnly,
                isNowPlayingAvailable: monitor.isNowPlayingAvailable,
                mediaState: mediaState,
                agentDetectionEnabled: agentDetectionEnabled,
                agentPowerPolicy: agentPowerPolicy,
                agentState: agentState,
                powerMode: power.currentMode,
                powerError: power.lastError
            )
            power.apply(mode: pre.desiredMode, reason: pre.assertionReason)

            guard printRow else { return }
            let elapsed = String(format: "+%.1fs", Date().timeIntervalSince(startedAt))
            let modeLabel: String
            switch power.currentMode {
            case .none:
                modeLabel = "none"
            case .systemOnly:
                modeLabel = "systemOnly"
            case .displayAndSystem:
                modeLabel = "displayAndSystem"
            }
            let sourceText = agentState.summaryText ?? mediaState.source ?? "-"
            print(
                "[\(elapsed)] audio=\(mediaState.audioActive ? "yes" : "no") " +
                "nowPlaying=\(mediaState.nowPlayingActive ? "yes" : "no") " +
                "playing=\(mediaState.isPlaying ? "yes" : "no") " +
                "agents=\(agentState.activeCount) " +
                "mode=\(modeLabel) " +
                "assertion=\(power.isHeld ? "held" : "none") " +
                "source=\(sourceText)"
            )
            fflush(stdout)
        }

        monitor.onUpdate = { _ in
            applyAndPrint(printRow: true)
        }
        agentMonitor.onUpdate = { _ in
            applyAndPrint(printRow: true)
        }

        let timer = Timer(timeInterval: 2.0, repeats: true) { _ in
            applyAndPrint(printRow: true)
        }
        RunLoop.main.add(timer, forMode: .common)

        monitor.start()
        if agentDetectionEnabled {
            agentMonitor.start()
        }
        print("  agent socket listening: \(agentMonitor.isSocketListening ? "yes" : "no")")
        let watchedList = agentMonitor.watchedAgents.map(\.cliName).sorted().joined(separator: ",")
        print("  watched log agents: \(watchedList.isEmpty ? "none" : watchedList)")
        applyAndPrint(printRow: true)

        while Date() < deadline {
            RunLoop.main.run(
                mode: .default,
                before: Date().addingTimeInterval(0.2)
            )
        }

        timer.invalidate()
        monitor.stop()
        agentMonitor.stop()
        power.release()
        applyAndPrint(printRow: true)
        print("done")
        fflush(stdout)
    }
}

enum AgentSelfTest {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run(binaryPath: String) -> Int32 {
        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("screenstay-selftest-\(UUID().uuidString)")

        do {
            try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        } catch {
            fputs("FAIL: cannot create temp directory: \(error)\n", stderr)
            return 1
        }
        defer { try? fm.removeItem(at: tempRoot) }

        let tests: [(String, () throws -> Void)] = [
            ("Hook installer (all 8 agents, idempotency, preservation, uninstall)", {
                try testHookInstaller(tempRoot: tempRoot, binaryPath: binaryPath)
            }),
            ("Hook CLI stdout & fail-open latency", {
                try testHookCLISubprocess(tempRoot: tempRoot, binaryPath: binaryPath)
            }),
            ("Unix datagram IPC & lease state machine", {
                try testAgentMonitorIPCAndLeases(tempRoot: tempRoot, binaryPath: binaryPath)
            }),
            ("Session JSONL tail state classification", {
                try testSessionTailClassification()
            }),
            ("KeepAwakeCoordinator power mode arbitration", {
                try testCoordinatorArbitration()
            }),
            ("FSEvents session watcher live trigger & release", {
                try testLiveFSEventsWatcher(tempRoot: tempRoot)
            })
        ]

        var passed = 0
        for (name, block) in tests {
            do {
                try block()
                passed += 1
                print("PASS: \(name)")
            } catch {
                fputs("FAIL: \(name) -> \(error)\n", stderr)
                return 1
            }
        }

        print("ALL PASS (\(passed)/\(tests.count))")
        return 0
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(description: message)
        }
    }

    private static func waitUntil(timeout: TimeInterval, predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() {
                return true
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    private static func runProcess(
        executable: String,
        arguments: [String],
        stdinText: String? = nil,
        environment: [String: String] = [:]
    ) throws -> (status: Int32, stdout: String, elapsed: TimeInterval) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        for (k, v) in environment {
            env[k] = v
        }
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        if let stdinText {
            let inPipe = Pipe()
            process.standardInput = inPipe
            if let data = stdinText.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            inPipe.fileHandleForWriting.closeFile()
        }

        let start = Date()
        try process.run()
        process.waitUntilExit()
        let elapsed = Date().timeIntervalSince(start)

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stdout = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, stdout, elapsed)
    }

    // MARK: - Test cases

    private static func testHookInstaller(tempRoot: URL, binaryPath: String) throws {
        let fm = FileManager.default
        let fakeHome = tempRoot.appendingPathComponent("home")
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        let seedFiles: [(String, [String: Any])] = [
            (".claude/settings.json", [
                "model": "sonnet",
                "hooks": [
                    "Stop": [
                        ["matcher": "", "hooks": [["type": "command", "command": "echo user-claude-stop"]]]
                    ]
                ]
            ]),
            (".codex/hooks.json", [
                "description": "user hooks",
                "hooks": [
                    "Stop": [
                        ["hooks": [["type": "command", "command": "echo user-codex-stop"]]]
                    ]
                ]
            ]),
            (".gemini/settings.json", [
                "theme": "dark",
                "hooks": [
                    "BeforeAgent": [
                        ["matcher": "*", "hooks": [["name": "user-gemini", "type": "command", "command": "echo user-gemini"]]]
                    ]
                ]
            ]),
            (".gemini/config/hooks.json", [
                "user-custom-hook": [
                    "enabled": true,
                    "Stop": [["type": "command", "command": "echo user-agy"]]
                ]
            ]),
            (".cursor/hooks.json", [
                "version": 1,
                "hooks": [
                    "stop": [["command": "echo user-cursor"]]
                ]
            ]),
            (".workbuddy/settings.json", [
                "workspaceMode": "dev",
                "hooks": [
                    "Stop": [
                        ["matcher": "", "hooks": [["type": "command", "command": "echo user-wb"]]]
                    ]
                ]
            ]),
            (".trae/hooks.json", [
                "hooks": [
                    "Stop": [
                        ["name": "user-trae", "enabled": true, "type": "command", "command": "echo user-trae"]
                    ]
                ]
            ])
        ]

        for (rel, obj) in seedFiles {
            let url = fakeHome.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url)
        }

        let installer = AgentHookInstaller(homeDirectory: fakeHome, executablePath: binaryPath)

        for agent in AgentKind.allCases {
            try installer.install(agent: agent)
            try expect(installer.isHookInstalled(agent), "\(agent.cliName) should report hookInstalled=true")
            // Idempotency check
            try installer.install(agent: agent)

            let text = try String(contentsOf: installer.configURL(for: agent), encoding: .utf8)
            try expect(!text.contains("\"PreToolUse\""), "\(agent.cliName) must not install PreToolUse")
            try expect(!text.contains("\"preToolUse\""), "\(agent.cliName) must not install preToolUse")
            try expect(!text.contains("\"decision\" : \"allow\""), "\(agent.cliName) must not emit decision allow")
            try expect(!text.contains("\"permission\" : \"allow\""), "\(agent.cliName) must not emit permission allow")

            if agent != .deepseekHarness {
                let backupPath = installer.configURL(for: agent).path + ".screenstay.bak"
                try expect(fm.fileExists(atPath: backupPath), "backup missing for \(agent.cliName)")
            }
        }

        // Verify idempotency (single ScreenStay entry per event) and preservation of user hooks
        let claudeText = try String(contentsOf: installer.configURL(for: .claudeCode), encoding: .utf8)
        let stopMatches = claudeText.components(separatedBy: "--hook claude-code Stop").count - 1
        try expect(stopMatches == 1, "expected exactly 1 Claude Stop entry after idempotent install, got \(stopMatches)")
        try expect(claudeText.contains("echo user-claude-stop"), "Claude user hook lost")
        try expect(claudeText.contains("\"sonnet\""), "Claude unrelated setting lost")

        // Uninstall all and verify user hooks remain intact
        for agent in AgentKind.allCases {
            let removed = try installer.uninstall(agent: agent)
            try expect(removed, "uninstall returned false for \(agent.cliName)")
            try expect(!installer.isHookInstalled(agent), "\(agent.cliName) still installed after uninstall")
        }

        let claudeAfter = try String(contentsOf: installer.configURL(for: .claudeCode), encoding: .utf8)
        try expect(claudeAfter.contains("echo user-claude-stop"), "Claude user hook lost after uninstall")
        try expect(!claudeAfter.contains("--hook claude-code"), "Claude ScreenStay hook left behind")

        let agyAfter = try String(contentsOf: installer.configURL(for: .antigravity), encoding: .utf8)
        try expect(agyAfter.contains("echo user-agy"), "Antigravity user hook lost after uninstall")

        // Nested Trae schema preservation test
        let nestedTraeHome = tempRoot.appendingPathComponent("home-trae-nested")
        let nestedTraeURL = nestedTraeHome.appendingPathComponent(".trae/hooks.json")
        try fm.createDirectory(at: nestedTraeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let nestedSeed: [String: Any] = [
            "hooks": [
                "Stop": [["hooks": [["type": "command", "command": "echo user-nested-trae"]]]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: nestedSeed, options: [.prettyPrinted])
            .write(to: nestedTraeURL)
        let nestedInstaller = AgentHookInstaller(homeDirectory: nestedTraeHome, executablePath: binaryPath)
        try nestedInstaller.install(agent: .trae)
        let nestedRaw = try JSONSerialization.jsonObject(with: Data(contentsOf: nestedTraeURL)) as? [String: Any]
        let nestedHooks = nestedRaw?["hooks"] as? [String: Any]
        let nestedPrompt = nestedHooks?["UserPromptSubmit"] as? [[String: Any]]
        try expect(nestedPrompt?.first?["hooks"] != nil, "nested Trae schema should be matched")
        try nestedInstaller.uninstall(agent: .trae)
        let nestedAfter = try String(contentsOf: nestedTraeURL, encoding: .utf8)
        try expect(nestedAfter.contains("echo user-nested-trae"), "nested Trae user hook lost")

        // Invalid JSON safeguard
        let brokenHome = tempRoot.appendingPathComponent("home-broken")
        let brokenURL = brokenHome.appendingPathComponent(".claude/settings.json")
        try fm.createDirectory(at: brokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{not-valid-json".write(to: brokenURL, atomically: true, encoding: .utf8)
        let brokenInstaller = AgentHookInstaller(homeDirectory: brokenHome, executablePath: binaryPath)
        var threw = false
        do {
            try brokenInstaller.install(agent: .claudeCode)
        } catch AgentInstallerError.invalidJSON {
            threw = true
        }
        try expect(threw, "invalid JSON must throw invalidJSON and not overwrite")
        let brokenContent = try String(contentsOf: brokenURL, encoding: .utf8)
        try expect(brokenContent == "{not-valid-json", "corrupt JSON file was modified")
    }

    private static func testHookCLISubprocess(tempRoot: URL, binaryPath: String) throws {
        try expect(
            AgentHookCLI.stdoutResponse(agent: .cursor, rawEvent: "beforeSubmitPrompt") == "{\"continue\":true}",
            "Cursor beforeSubmitPrompt stdout mismatch"
        )
        for agent in [AgentKind.claudeCode, .codex, .gemini, .antigravity, .workbuddy, .trae] {
            try expect(
                AgentHookCLI.stdoutResponse(agent: agent, rawEvent: "Stop") == "{}",
                "\(agent.cliName) stdout mismatch"
            )
        }

        let missingSocket = tempRoot.appendingPathComponent("nonexistent.sock").path
        let cursorRes = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "cursor", "beforeSubmitPrompt"],
            stdinText: "{\"conversation_id\":\"cur-test\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": missingSocket]
        )
        try expect(cursorRes.status == 0, "cursor hook exit status must be 0")
        try expect(cursorRes.stdout == "{\"continue\":true}", "cursor hook stdout mismatch: \(cursorRes.stdout)")
        try expect(cursorRes.elapsed < 0.5, "cursor fail-open took too long: \(cursorRes.elapsed)s")

        let claudeRes = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "claude-code", "UserPromptSubmit"],
            stdinText: "{\"session_id\":\"cl-test\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": missingSocket]
        )
        try expect(claudeRes.status == 0, "claude hook exit status must be 0")
        try expect(claudeRes.stdout == "{}", "claude hook stdout mismatch: \(claudeRes.stdout)")
        try expect(claudeRes.elapsed < 0.5, "claude fail-open took too long: \(claudeRes.elapsed)s")
    }

    private static func testAgentMonitorIPCAndLeases(tempRoot: URL, binaryPath: String) throws {
        let sockPath = tempRoot.appendingPathComponent("ipc.sock").path
        let emptyHome = tempRoot.appendingPathComponent("ipc-home")
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)

        let monitor = AgentMonitor(
            socketPath: sockPath,
            homeDirectory: emptyHome,
            activeTTL: 2.0,
            waitingGraceTTL: 0.4,
            stopDebounce: 0.3,
            logActiveTTL: 1.0,
            logPulseTTL: 0.4,
            sweepInterval: 0.1,
            enableSessionWatcher: false
        )
        monitor.start()
        defer { monitor.stop() }

        try expect(monitor.isSocketListening, "AgentMonitor socket failed to bind")

        // 1. Subprocess IPC: start + heartbeat
        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "claude-code", "UserPromptSubmit"],
            stdinText: "{\"session_id\":\"s-claude\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        try expect(
            waitUntil(timeout: 1.5) {
                monitor.state.isActive && monitor.state.primaryAgentName == "Claude Code"
            },
            "Claude start via Unix datagram did not activate monitor"
        )

        // 2. Antigravity Stop with fullyIdle=false stays active
        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "antigravity", "PreInvocation"],
            stdinText: "{\"conversationId\":\"s-agy\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        try expect(
            waitUntil(timeout: 1.5) { monitor.state.activeCount == 2 },
            "Antigravity start should bring activeCount to 2"
        )

        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "antigravity", "Stop"],
            stdinText: "{\"conversationId\":\"s-agy\",\"fullyIdle\":false}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        // Wait slightly longer than stopDebounce; Antigravity must remain active!
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.45))
        try expect(
            monitor.state.activeSessions.contains { $0.agent == .antigravity && $0.sessionId == "s-agy" },
            "Antigravity fullyIdle=false should NOT release"
        )

        // Antigravity Stop with fullyIdle=true releases after debounce
        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "antigravity", "Stop"],
            stdinText: "{\"conversationId\":\"s-agy\",\"fullyIdle\":true}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        try expect(
            waitUntil(timeout: 1.5) {
                !monitor.state.activeSessions.contains { $0.agent == .antigravity }
            },
            "Antigravity fullyIdle=true should release after debounce"
        )

        // Clear Claude via session-end
        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "claude-code", "SessionEnd"],
            stdinText: "{\"session_id\":\"s-claude\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        try expect(
            waitUntil(timeout: 1.5) { !monitor.state.isActive },
            "SessionEnd should release immediately"
        )

        // 3. Multi-agent concurrency
        let t0 = Date()
        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .start, sessionId: "cx1", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            now: t0
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .cursor, phase: .start, sessionId: "cur1", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            now: t0
        )
        try expect(monitor.state.activeCount == 2, "concurrent sessions should count 2")
        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .sessionEnd, sessionId: "cx1", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            now: t0
        )
        try expect(monitor.state.activeCount == 1 && monitor.state.primaryAgentName == "Cursor", "Cursor should remain active")
        monitor.ingestForTesting(
            AgentHookPacket(agent: .cursor, phase: .sessionEnd, sessionId: "cur1", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            now: t0
        )
        try expect(!monitor.state.isActive, "all sessions ended should be inactive")

        // 4. Waiting caps TTL to waitingGraceTTL (0.4s)
        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .start, sessionId: "wait-1", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            now: t0
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .waiting, sessionId: "wait-1", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            now: t0
        )
        monitor.sweepNow(now: t0.addingTimeInterval(0.2))
        try expect(monitor.state.isActive, "waiting session should stay active inside grace")
        monitor.sweepNow(now: t0.addingTimeInterval(0.5))
        try expect(!monitor.state.isActive, "waiting session should expire after grace")

        // 5. Dead PID reclamation
        let shortProc = Process()
        shortProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try shortProc.run()
        let deadPID = shortProc.processIdentifier
        shortProc.waitUntilExit()

        monitor.ingestForTesting(
            AgentHookPacket(agent: .gemini, phase: .start, sessionId: "dead-1", ownerPID: deadPID, fullyIdle: nil, timestamp: 0),
            now: Date()
        )
        try expect(monitor.state.isActive, "dead PID test session inserted")
        monitor.sweepNow(now: Date())
        try expect(!monitor.state.isActive, "dead PID must be reclaimed on sweep")

        // 6. Hard TTL expiry
        monitor.ingestForTesting(
            AgentHookPacket(agent: .workbuddy, phase: .start, sessionId: "ttl-1", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            now: t0
        )
        monitor.sweepNow(now: t0.addingTimeInterval(2.1))
        try expect(!monitor.state.isActive, "session should expire after activeTTL")
    }

    private static func testSessionTailClassification() throws {
        // Claude Code
        let claudeUser = Data("{\"type\":\"user\",\"message\":{\"role\":\"user\"}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeUser) == .heartbeat,
            "Claude user should classify as heartbeat"
        )
        let claudeTool = Data("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\"}]}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeTool) == .heartbeat,
            "Claude tool_use should classify as heartbeat"
        )
        let claudeDone = Data("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"stop_reason\":\"end_turn\"}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeDone) == .stop,
            "Claude end_turn should classify as stop"
        )

        // Codex
        let codexStart = Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"turn_started\"}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .codex, data: codexStart) == .heartbeat,
            "Codex turn_started should classify as heartbeat"
        )
        let codexDone = Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .codex, data: codexDone) == .stop,
            "Codex task_complete should classify as stop"
        )

        // DeepSeek Harness
        let dshStart = Data("{\"type\":\"turn/start\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .deepseekHarness, data: dshStart) == .heartbeat,
            "DSH turn/start should classify as heartbeat"
        )
        let dshDone = Data("{\"type\":\"turn/end\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .deepseekHarness, data: dshDone) == .stop,
            "DSH turn/end should classify as stop"
        )

        // Antigravity
        let agyTool = Data("{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[{\"name\":\"read_file\"}]}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .antigravity, data: agyTool) == .heartbeat,
            "Antigravity PLANNER_RESPONSE with tool_calls should classify as heartbeat"
        )
        let agyDone = Data("{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"tool_calls\":[]}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .antigravity, data: agyDone) == .stop,
            "Antigravity PLANNER_RESPONSE DONE without tool_calls should classify as stop"
        )
    }

    private static func testCoordinatorArbitration() throws {
        let now = Date()
        let activeAgent = AgentMonitorState(activeSessions: [
            AgentSessionInfo(
                agent: .claudeCode,
                sessionId: "s1",
                ownerPID: 0,
                source: .hook,
                startedAt: now,
                lastActivityAt: now,
                expiresAt: now.addingTimeInterval(60),
                isWaitingForUser: false,
                pendingStopAt: nil
            )
        ])

        let mediaOnly = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(isPlaying: true, source: "Music", audioActive: false, nowPlayingActive: true),
            agentDetectionEnabled: true,
            agentPowerPolicy: .displayAndSystem,
            agentState: AgentMonitorState(),
            powerMode: .displayAndSystem,
            powerError: nil
        )
        try expect(mediaOnly.desiredMode == .displayAndSystem && mediaOnly.dotTone == .green, "media only arbitration mismatch")

        let agentSysOnly = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(),
            agentDetectionEnabled: true,
            agentPowerPolicy: .systemOnly,
            agentState: activeAgent,
            powerMode: .systemOnly,
            powerError: nil
        )
        try expect(agentSysOnly.desiredMode == .systemOnly && agentSysOnly.dotTone == .blue, "agent systemOnly arbitration mismatch")

        let bothStrongerWins = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(isPlaying: true, source: "Music", audioActive: false, nowPlayingActive: true),
            agentDetectionEnabled: true,
            agentPowerPolicy: .systemOnly,
            agentState: activeAgent,
            powerMode: .displayAndSystem,
            powerError: nil
        )
        try expect(bothStrongerWins.desiredMode == .displayAndSystem && bothStrongerWins.dotTone == .green, "media should upgrade systemOnly to displayAndSystem")

        let masterOff = KeepAwakeCoordinator.evaluate(
            enabled: false,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(isPlaying: true, source: "Music", audioActive: false, nowPlayingActive: true),
            agentDetectionEnabled: true,
            agentPowerPolicy: .displayAndSystem,
            agentState: activeAgent,
            powerMode: .none,
            powerError: nil
        )
        try expect(masterOff.desiredMode == .none && masterOff.dotTone == nil, "disabled master switch should yield .none")

        let assertionFailed = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(),
            agentDetectionEnabled: true,
            agentPowerPolicy: .displayAndSystem,
            agentState: activeAgent,
            powerMode: .none,
            powerError: "err"
        )
        try expect(assertionFailed.dotTone == .orange, "failed assertion should show orange dot")
    }

    private static func testLiveFSEventsWatcher(tempRoot: URL) throws {
        let fsHome = tempRoot.appendingPathComponent("fs-home")
        let dshDir = fsHome.appendingPathComponent(".dsh/sessions")
        try FileManager.default.createDirectory(at: dshDir, withIntermediateDirectories: true)

        let sockPath = tempRoot.appendingPathComponent("fs.sock").path
        let monitor = AgentMonitor(
            socketPath: sockPath,
            homeDirectory: fsHome,
            enableSessionWatcher: true
        )
        monitor.start()
        defer { monitor.stop() }

        try expect(monitor.watchedAgents.contains(.deepseekHarness), "FSEvents watcher should detect .dsh/sessions")

        let logFile = dshDir.appendingPathComponent("session.jsonl")
        try Data("{\"type\":\"turn/start\"}\n".utf8).write(to: logFile)

        try expect(
            waitUntil(timeout: 4.0) {
                monitor.state.isActive && monitor.state.primaryAgentName == "DeepSeek Harness"
            },
            "FSEvents watcher did not pick up DSH turn/start"
        )

        let handle = try FileHandle(forWritingTo: logFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"type\":\"turn/end\"}\n".utf8))
        try handle.close()

        try expect(
            waitUntil(timeout: 4.0) { !monitor.state.isActive },
            "FSEvents watcher did not release on DSH turn/end"
        )
    }
}
