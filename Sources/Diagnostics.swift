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

        let enabled = UserDefaults.standard.object(
            forKey: "enabled"
        ) as? Bool ?? true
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
        print("  master switch: \(enabled ? "enabled" : "disabled")")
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

        func applyPower() {
            let mediaState = monitor.state
            let agentState = agentMonitor.state
            let pre = KeepAwakeCoordinator.evaluate(
                enabled: enabled,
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
        }

        func printStatus() {
            let mediaState = monitor.state
            let agentState = agentMonitor.state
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
            applyPower()
            printStatus()
        }
        agentMonitor.onUpdate = { _ in
            applyPower()
            printStatus()
        }

        let timer = Timer(timeInterval: 2.0, repeats: true) { _ in
            applyPower()
            printStatus()
        }
        RunLoop.main.add(timer, forMode: .common)

        monitor.start()
        if agentDetectionEnabled {
            agentMonitor.start()
        }
        print("  agent socket listening: \(agentMonitor.isSocketListening ? "yes" : "no")")
        let watchedList = agentMonitor.watchedAgents.map(\.cliName).sorted().joined(separator: ",")
        print("  watched log agents: \(watchedList.isEmpty ? "none" : watchedList)")
        applyPower()
        printStatus()

        while Date() < deadline {
            RunLoop.main.run(
                mode: .default,
                before: Date().addingTimeInterval(0.2)
            )
        }

        timer.invalidate()
        monitor.onUpdate = nil
        agentMonitor.onUpdate = nil
        monitor.stop()
        agentMonitor.stop()
        power.release()
        printStatus()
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
            ("Hook installer (9 hook agents + Claude Desktop + Gemini + DoubaoWork)", {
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
            ]),
            (".qoder/settings.json", [
                "enabledPlugins": [
                    "qoder-context@qoderapp-bundler": true
                ],
                "hooks": [
                    "Stop": [
                        ["matcher": "", "hooks": [["type": "command", "command": "echo user-qoder-stop"]]]
                    ]
                ]
            ]),
            (".zcode/cli/config.json", [
                "mcp": [
                    "servers": [
                        "demo": ["command": "echo"]
                    ]
                ],
                "hooks": [
                    "enabled": false,
                    "events": [
                        "Stop": [
                            ["hooks": [["type": "command", "command": "echo user-zcode-stop"]]]
                        ]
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

        for agent in AgentKind.allCases where agent.supportsHooks {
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

        let zcodeRaw = try JSONSerialization.jsonObject(with: Data(contentsOf: installer.configURL(for: .zcode))) as? [String: Any]
        let zcodeHooks = zcodeRaw?["hooks"] as? [String: Any]
        let zcodeEvents = zcodeHooks?["events"] as? [String: Any]
        try expect((zcodeHooks?["enabled"] as? Bool) == true, "ZCode hooks.enabled must be set to true")
        for ev in ["UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "PermissionRequest", "Stop"] {
            try expect(zcodeEvents?[ev] != nil, "ZCode missing event \(ev)")
        }
        let zcodeText = try String(contentsOf: installer.configURL(for: .zcode), encoding: .utf8)
        try expect(!zcodeText.contains("\"matcher\""), "ZCode hooks must omit matcher")
        try expect(zcodeText.contains("echo user-zcode-stop"), "ZCode user hook lost")
        try expect(zcodeText.contains("\"mcp\""), "ZCode unrelated mcp setting lost")

        // Uninstall all and verify user hooks remain intact
        for agent in AgentKind.allCases where agent.supportsHooks {
            let removed = try installer.uninstall(agent: agent)
            try expect(removed, "uninstall returned false for \(agent.cliName)")
            try expect(!installer.isHookInstalled(agent), "\(agent.cliName) still installed after uninstall")
        }

        let claudeAfter = try String(contentsOf: installer.configURL(for: .claudeCode), encoding: .utf8)
        try expect(claudeAfter.contains("echo user-claude-stop"), "Claude user hook lost after uninstall")
        try expect(!claudeAfter.contains("--hook claude-code"), "Claude ScreenStay hook left behind")

        let agyAfter = try String(contentsOf: installer.configURL(for: .antigravity), encoding: .utf8)
        try expect(agyAfter.contains("echo user-agy"), "Antigravity user hook lost after uninstall")

        let qoderAfter = try String(contentsOf: installer.configURL(for: .qoder), encoding: .utf8)
        try expect(qoderAfter.contains("echo user-qoder-stop"), "Qoder user hook lost after uninstall")
        try expect(qoderAfter.contains("qoder-context@qoderapp-bundler"), "Qoder unrelated enabledPlugins lost")
        try expect(!qoderAfter.contains("--hook qoder"), "Qoder ScreenStay hook left behind")

        let zcodeAfter = try String(contentsOf: installer.configURL(for: .zcode), encoding: .utf8)
        try expect(zcodeAfter.contains("echo user-zcode-stop"), "ZCode user hook lost after uninstall")
        try expect(zcodeAfter.contains("\"mcp\""), "ZCode unrelated mcp setting lost after uninstall")
        try expect(!zcodeAfter.contains("--hook zcode"), "ZCode ScreenStay hook left behind")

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

        // Non-array hooks[event] & non-object hooks safeguard
        let objEventHome = tempRoot.appendingPathComponent("home-obj-event")
        let objEventURL = objEventHome.appendingPathComponent(".claude/settings.json")
        try fm.createDirectory(at: objEventURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let objEventSeed = "{\n  \"hooks\" : {\n    \"Stop\" : {\n      \"command\" : \"echo keep-me\"\n    }\n  }\n}"
        try objEventSeed.write(to: objEventURL, atomically: true, encoding: .utf8)
        let objEventInstaller = AgentHookInstaller(homeDirectory: objEventHome, executablePath: binaryPath)
        var threwObjEvent = false
        do {
            try objEventInstaller.install(agent: .claudeCode)
        } catch AgentInstallerError.unsupportedStructure {
            threwObjEvent = true
        }
        try expect(threwObjEvent, "object-form hooks[event] must throw unsupportedStructure")
        try expect(
            try String(contentsOf: objEventURL, encoding: .utf8) == objEventSeed,
            "object-form hooks[event] file must remain untouched"
        )

        let badHooksHome = tempRoot.appendingPathComponent("home-bad-hooks")
        let badHooksURL = badHooksHome.appendingPathComponent(".codex/hooks.json")
        try fm.createDirectory(at: badHooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let badHooksSeed = "{\n  \"hooks\" : [\"legacy\"]\n}"
        try badHooksSeed.write(to: badHooksURL, atomically: true, encoding: .utf8)
        let badHooksInstaller = AgentHookInstaller(homeDirectory: badHooksHome, executablePath: binaryPath)
        var threwBadHooks = false
        do {
            try badHooksInstaller.install(agent: .codex)
        } catch AgentInstallerError.unsupportedStructure {
            threwBadHooks = true
        }
        try expect(threwBadHooks, "non-object root[hooks] must throw unsupportedStructure")
        try expect(
            try String(contentsOf: badHooksURL, encoding: .utf8) == badHooksSeed,
            "non-object root[hooks] file must remain untouched"
        )

        let badZCodeEventsHome = tempRoot.appendingPathComponent("home-bad-zcode-events")
        let badZCodeEventsURL = badZCodeEventsHome.appendingPathComponent(".zcode/cli/config.json")
        try fm.createDirectory(at: badZCodeEventsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let badZCodeEventsSeed = "{\n  \"hooks\" : {\n    \"enabled\" : true,\n    \"events\" : [\"legacy\"]\n  }\n}"
        try badZCodeEventsSeed.write(to: badZCodeEventsURL, atomically: true, encoding: .utf8)
        let badZCodeInstaller = AgentHookInstaller(homeDirectory: badZCodeEventsHome, executablePath: binaryPath)
        var threwBadZCodeEvents = false
        do {
            try badZCodeInstaller.install(agent: .zcode)
        } catch AgentInstallerError.unsupportedStructure {
            threwBadZCodeEvents = true
        }
        try expect(threwBadZCodeEvents, "non-object ZCode hooks.events must throw unsupportedStructure")
        try expect(
            try String(contentsOf: badZCodeEventsURL, encoding: .utf8) == badZCodeEventsSeed,
            "non-object ZCode hooks.events file must remain untouched"
        )

        // Mixed non-dict array items preserved across install and uninstall
        let mixedHome = tempRoot.appendingPathComponent("home-mixed-array")
        let mixedURL = mixedHome.appendingPathComponent(".claude/settings.json")
        try fm.createDirectory(at: mixedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let mixedSeed: [String: Any] = [
            "hooks": [
                "Stop": ["user-string-entry", ["matcher": "", "hooks": [["type": "command", "command": "echo keep"]]]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: mixedSeed, options: [.prettyPrinted])
            .write(to: mixedURL)
        let mixedInstaller = AgentHookInstaller(homeDirectory: mixedHome, executablePath: binaryPath)
        try mixedInstaller.install(agent: .claudeCode)
        let mixedAfterInstall = try String(contentsOf: mixedURL, encoding: .utf8)
        try expect(mixedAfterInstall.contains("user-string-entry"), "mixed array string entry lost on install")
        try mixedInstaller.uninstall(agent: .claudeCode)
        let mixedAfterUninstall = try String(contentsOf: mixedURL, encoding: .utf8)
        try expect(mixedAfterUninstall.contains("user-string-entry"), "mixed array string entry lost on uninstall")
        try expect(mixedAfterUninstall.contains("echo keep"), "mixed array user hook lost on uninstall")

        // Stale hook executable path detection and repair
        let repairHome = tempRoot.appendingPathComponent("home-repair")
        let repairURL = repairHome.appendingPathComponent(".claude/settings.json")
        try fm.createDirectory(at: repairURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let repairSeed: [String: Any] = [
            "hooks": [
                "Stop": [["matcher": "", "hooks": [["type": "command", "command": "echo keep-me-repair"]]]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: repairSeed, options: [.prettyPrinted])
            .write(to: repairURL)

        let staleExe = "/tmp/nonexistent-old-dir-\(UUID().uuidString)/ScreenStay.app/Contents/MacOS/ScreenStay"
        let staleInstaller = AgentHookInstaller(homeDirectory: repairHome, executablePath: staleExe)
        try staleInstaller.install(agent: .claudeCode)

        let currentInstaller = AgentHookInstaller(homeDirectory: repairHome, executablePath: binaryPath)
        let staleStatus = currentInstaller.status(for: .claudeCode)
        try expect(staleStatus.hookInstalled, "stale hook should still report hookInstalled=true")
        try expect(staleStatus.hookNeedsRepair, "stale hook executable must set hookNeedsRepair=true")
        try expect(staleStatus.modeDescription == "路径失效 · 需修复", "stale status description mismatch")
        try expect(currentInstaller.agentsNeedingHookRepair() == [.claudeCode], "agentsNeedingHookRepair mismatch")

        let repairOutcome = currentInstaller.repairStaleHooks()
        try expect(repairOutcome.errors.isEmpty, "repairStaleHooks should succeed without errors")
        try expect(repairOutcome.repaired.map(\.agent) == [.claudeCode], "repairStaleHooks should repair claude-code")
        let repairedStatus = currentInstaller.status(for: .claudeCode)
        try expect(!repairedStatus.hookNeedsRepair, "hookNeedsRepair should clear after repair")
        try expect(currentInstaller.agentsNeedingHookRepair().isEmpty, "agentsNeedingHookRepair should be empty after repair")

        let repairedText = try String(contentsOf: repairURL, encoding: .utf8)
        try expect(repairedText.contains(binaryPath), "repaired hook should contain current binaryPath")
        try expect(!repairedText.contains(staleExe), "repaired hook should not contain old stale path")
        try expect(repairedText.contains("echo keep-me-repair"), "repair must preserve existing user hooks")

        // Trae CN-only detection, ~/.trae-cn/hooks.json target, log root detection, and official version=1 nested format
        let traeCNHome = tempRoot.appendingPathComponent("home-trae-cn")
        let traeCNLogs = traeCNHome.appendingPathComponent("Library/Application Support/Trae CN/logs")
        try fm.createDirectory(at: traeCNLogs, withIntermediateDirectories: true)
        let traeCNInstaller = AgentHookInstaller(homeDirectory: traeCNHome, executablePath: binaryPath)
        try expect(traeCNInstaller.isAgentDetected(.trae), "Trae CN should be detected via Application Support/Trae CN")
        try expect(traeCNInstaller.hasSessionLogRoot(.trae), "Trae CN should detect Library/Application Support/Trae CN/logs")
        let preInstallTraeCN = traeCNInstaller.status(for: .trae)
        try expect(preInstallTraeCN.sessionLogAvailable, "Trae CN status should report sessionLogAvailable=true")
        try expect(
            preInstallTraeCN.modeDescription == "日志监听中（零配置）",
            "Trae CN zero-config modeDescription mismatch: \(preInstallTraeCN.modeDescription)"
        )
        let cnHookURL = traeCNHome.appendingPathComponent(".trae-cn/hooks.json")
        let intlHookURL = traeCNHome.appendingPathComponent(".trae/hooks.json")
        try expect(traeCNInstaller.configURL(for: .trae).path == cnHookURL.path, "Trae CN should resolve to ~/.trae-cn/hooks.json")
        try traeCNInstaller.install(agent: .trae)
        try expect(fm.fileExists(atPath: cnHookURL.path), "~/.trae-cn/hooks.json should be created")
        try expect(!fm.fileExists(atPath: intlHookURL.path), "~/.trae/hooks.json must not be created for Trae CN-only home")
        let cnRaw = try JSONSerialization.jsonObject(with: Data(contentsOf: cnHookURL)) as? [String: Any]
        try expect((cnRaw?["version"] as? Int) == 1, "Trae CN hooks.json should include version=1")
        let cnHooks = cnRaw?["hooks"] as? [String: Any]
        let cnPostTool = cnHooks?["PostToolUse"] as? [[String: Any]]
        try expect((cnPostTool?.first?["matcher"] as? String) == "*", "Trae CN PostToolUse should include matcher=*")
        try expect(cnPostTool?.first?["hooks"] is [[String: Any]], "Trae CN default hooks should use nested hooks array")
        let postInstallTraeCN = traeCNInstaller.status(for: .trae)
        try expect(postInstallTraeCN.hookInstalled, "Trae CN status should report hookInstalled=true")
        try expect(!postInstallTraeCN.hookNeedsRepair, "Trae CN status should not need repair")
        try expect(
            postInstallTraeCN.modeDescription == "日志监听中 · 已写入 Hook",
            "Trae CN log+hook modeDescription mismatch: \(postInstallTraeCN.modeDescription)"
        )
        try expect(try traeCNInstaller.uninstall(agent: .trae), "Trae CN uninstall should return true")
        try expect(!traeCNInstaller.status(for: .trae).hookInstalled, "Trae CN should be uninstalled cleanly")
        try expect(
            traeCNInstaller.status(for: .trae).modeDescription == "日志监听中（零配置）",
            "Trae CN uninstall should restore zero-config modeDescription"
        )

        // Dual Trae + Trae CN installation & removal
        let dualTraeHome = tempRoot.appendingPathComponent("home-trae-dual")
        try fm.createDirectory(at: dualTraeHome.appendingPathComponent(".trae"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dualTraeHome.appendingPathComponent(".trae-cn"), withIntermediateDirectories: true)
        let dualInstaller = AgentHookInstaller(homeDirectory: dualTraeHome, executablePath: binaryPath)
        try expect(dualInstaller.configURLs(for: .trae).count == 2, "dual Trae home should target both configs")
        try dualInstaller.install(agent: .trae)
        try expect(fm.fileExists(atPath: dualTraeHome.appendingPathComponent(".trae/hooks.json").path), "dual install missing .trae/hooks.json")
        try expect(fm.fileExists(atPath: dualTraeHome.appendingPathComponent(".trae-cn/hooks.json").path), "dual install missing .trae-cn/hooks.json")
        try expect(!dualInstaller.status(for: .trae).hookNeedsRepair, "dual install should satisfy both configs")
        try expect(
            dualInstaller.status(for: .trae).modeDescription == "已写入 Hook（需在 Trae 开启全局 Hooks）",
            "hook-only Trae modeDescription mismatch: \(dualInstaller.status(for: .trae).modeDescription)"
        )
        try expect(try dualInstaller.uninstall(agent: .trae), "dual uninstall should return true")
        try expect(!dualInstaller.status(for: .trae).hookInstalled, "dual uninstall should clear both configs")

        // Claude Desktop detection (official Claude + custom 3P Claude-3p)
        let claudeDesktopHome = tempRoot.appendingPathComponent("home-claude-desktop")
        try fm.createDirectory(
            at: claudeDesktopHome.appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions"),
            withIntermediateDirectories: true
        )
        let claudeDesktopInstaller = AgentHookInstaller(homeDirectory: claudeDesktopHome, executablePath: binaryPath)
        try expect(claudeDesktopInstaller.isAgentDetected(.claudeCode), "Claude Desktop should be detected")
        try expect(claudeDesktopInstaller.hasSessionLogRoot(.claudeCode), "Claude Desktop local-agent-mode-sessions should be detected")

        let claude3pHome = tempRoot.appendingPathComponent("home-claude-3p")
        try fm.createDirectory(
            at: claude3pHome.appendingPathComponent("Library/Application Support/Claude-3p/local-agent-mode-sessions"),
            withIntermediateDirectories: true
        )
        let claude3pInstaller = AgentHookInstaller(homeDirectory: claude3pHome, executablePath: binaryPath)
        try expect(claude3pInstaller.isAgentDetected(.claudeCode), "Claude-3p Desktop should be detected")
        try expect(claude3pInstaller.hasSessionLogRoot(.claudeCode), "Claude-3p local-agent-mode-sessions should be detected")

        // Gemini Desktop zero-config detection & no-op hook install/uninstall safety
        let geminiHome = tempRoot.appendingPathComponent("home-gemini")
        try fm.createDirectory(
            at: geminiHome.appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Logs"),
            withIntermediateDirectories: true
        )
        let geminiInstaller = AgentHookInstaller(homeDirectory: geminiHome, executablePath: binaryPath)
        try expect(geminiInstaller.isAgentDetected(.gemini), "Gemini Desktop should be detected")
        try expect(geminiInstaller.hasSessionLogRoot(.gemini), "Gemini Desktop Logs directory should be detected")
        let geminiStatus = geminiInstaller.status(for: .gemini)
        try expect(!geminiStatus.hookInstalled && !geminiStatus.hookNeedsRepair, "Gemini should not report hook installed/repair")
        try expect(geminiStatus.modeDescription == "日志监听中（零配置）", "Gemini status mismatch: \(geminiStatus.modeDescription)")
        let geminiInstallAll = geminiInstaller.installAllDetected()
        try expect(geminiInstallAll.errors.isEmpty, "installAllDetected must succeed cleanly with Gemini present")
        try expect(!geminiInstallAll.installed.contains(where: { $0.agent == .gemini }), "installAllDetected must skip Gemini")
        try expect(try !geminiInstaller.uninstall(agent: .gemini), "uninstall(gemini) must return false")

        // DoubaoWork zero-config detection & no-op hook install/uninstall safety
        let doubaoHome = tempRoot.appendingPathComponent("home-doubao")
        try fm.createDirectory(
            at: doubaoHome.appendingPathComponent("Library/Application Support/DoubaoWork/sdk_storage/log"),
            withIntermediateDirectories: true
        )
        let doubaoInstaller = AgentHookInstaller(homeDirectory: doubaoHome, executablePath: binaryPath)
        try expect(doubaoInstaller.isAgentDetected(.doubaoWork), "DoubaoWork should be detected")
        try expect(doubaoInstaller.hasSessionLogRoot(.doubaoWork), "DoubaoWork sdk_storage/log should be detected")
        let doubaoStatus = doubaoInstaller.status(for: .doubaoWork)
        try expect(!doubaoStatus.hookInstalled && !doubaoStatus.hookNeedsRepair, "DoubaoWork should not report hook installed/repair")
        try expect(doubaoStatus.modeDescription == "日志监听中（零配置）", "DoubaoWork status mismatch: \(doubaoStatus.modeDescription)")
        let doubaoInstallAll = doubaoInstaller.installAllDetected()
        try expect(doubaoInstallAll.errors.isEmpty, "installAllDetected must succeed cleanly with DoubaoWork present")
        try expect(!doubaoInstallAll.installed.contains(where: { $0.agent == .doubaoWork }), "installAllDetected must skip DoubaoWork")
        try expect(try !doubaoInstaller.uninstall(agent: .doubaoWork), "uninstall(doubaoWork) must return false")

        // Qoder CN-only detection, ~/.qoder-cn/settings.json target, and log root detection
        let qoderCNHome = tempRoot.appendingPathComponent("home-qoder-cn")
        try fm.createDirectory(at: qoderCNHome.appendingPathComponent(".qoder-cn/projects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: qoderCNHome.appendingPathComponent("Library/Application Support/Qoder/qodercli"), withIntermediateDirectories: true)
        let qoderCNInstaller = AgentHookInstaller(homeDirectory: qoderCNHome, executablePath: binaryPath)
        try expect(qoderCNInstaller.isAgentDetected(.qoder), "Qoder CN should be detected via ~/.qoder-cn")
        try expect(qoderCNInstaller.hasSessionLogRoot(.qoder), "Qoder CN should detect ~/.qoder-cn/projects")
        let qoderCNHookURL = qoderCNHome.appendingPathComponent(".qoder-cn/settings.json")
        let qoderIntlHookURL = qoderCNHome.appendingPathComponent(".qoder/settings.json")
        try expect(qoderCNInstaller.configURL(for: .qoder).path == qoderCNHookURL.path, "Qoder CN should target ~/.qoder-cn/settings.json")
        try qoderCNInstaller.install(agent: .qoder)
        try expect(fm.fileExists(atPath: qoderCNHookURL.path), "~/.qoder-cn/settings.json should be created")
        try expect(!fm.fileExists(atPath: qoderIntlHookURL.path), "~/.qoder/settings.json must not be created for Qoder CN-only home")
        try expect(qoderCNInstaller.status(for: .qoder).hookInstalled, "Qoder CN should report hookInstalled=true")
        try expect(try qoderCNInstaller.uninstall(agent: .qoder), "Qoder CN uninstall should return true")
        try expect(!qoderCNInstaller.status(for: .qoder).hookInstalled, "Qoder CN should be uninstalled cleanly")

        // Menu ordering invariant: overseas (with Gemini directly below Antigravity) -> domestic -> pure-Chinese at the bottom
        let allCases = AgentKind.allCases
        let expectedOrder: [AgentKind] = [
            .claudeCode,
            .codex,
            .antigravity,
            .gemini,
            .cursor,
            .deepseekHarness,
            .workbuddy,
            .trae,
            .qoder,
            .zcode,
            .doubaoWork
        ]
        try expect(allCases == expectedOrder, "AgentKind.allCases order mismatch: \(allCases.map(\.cliName))")
        if let antigravityIndex = allCases.firstIndex(of: .antigravity),
           let geminiIndex = allCases.firstIndex(of: .gemini) {
            try expect(antigravityIndex + 1 == geminiIndex, "Gemini must appear immediately below Antigravity")
        }
        var seenPureChinese = false
        for agent in allCases {
            let hasASCIIAlpha = agent.displayName.unicodeScalars.contains {
                $0.isASCII && (($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122))
            }
            if !hasASCIIAlpha {
                seenPureChinese = true
            } else {
                try expect(!seenPureChinese, "Pure-Chinese agent names must stay at the bottom of the menu")
            }
        }
    }

    private static func testHookCLISubprocess(tempRoot: URL, binaryPath: String) throws {
        try expect(
            AgentHookCLI.stdoutResponse(agent: .cursor, rawEvent: "beforeSubmitPrompt") == "{\"continue\":true}",
            "Cursor beforeSubmitPrompt stdout mismatch"
        )
        try expect(
            AgentHookCLI.stdoutResponse(agent: .zcode, rawEvent: "Stop") == "",
            "ZCode stdout must be empty"
        )
        for agent in [AgentKind.claudeCode, .codex, .antigravity, .workbuddy, .trae, .qoder] {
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

        let zcodeStartRes = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "zcode", "UserPromptSubmit"],
            stdinText: "{\"session_id\":\"zc-test\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": missingSocket]
        )
        try expect(zcodeStartRes.status == 0, "zcode UserPromptSubmit exit status must be 0")
        try expect(zcodeStartRes.stdout == "", "zcode UserPromptSubmit stdout must be empty: \(zcodeStartRes.stdout)")
        try expect(zcodeStartRes.elapsed < 0.5, "zcode UserPromptSubmit fail-open took too long: \(zcodeStartRes.elapsed)s")

        let zcodeFailRes = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "zcode", "PostToolUseFailure"],
            stdinText: "{\"session_id\":\"zc-test\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": missingSocket]
        )
        try expect(zcodeFailRes.status == 0, "zcode PostToolUseFailure exit status must be 0")
        try expect(zcodeFailRes.stdout == "", "zcode PostToolUseFailure stdout must be empty: \(zcodeFailRes.stdout)")
        try expect(zcodeFailRes.elapsed < 0.5, "zcode PostToolUseFailure fail-open took too long: \(zcodeFailRes.elapsed)s")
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
                monitor.state.isActive && monitor.state.primaryAgentName == "Claude / Claude Code"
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

        // ZCode IPC lifecycle (UserPromptSubmit -> PostToolUseFailure -> Stop)
        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "zcode", "UserPromptSubmit"],
            stdinText: "{\"session_id\":\"s-zcode\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        try expect(
            waitUntil(timeout: 1.5) {
                monitor.state.isActive && monitor.state.primaryAgentName == "ZCode"
            },
            "ZCode UserPromptSubmit did not activate monitor"
        )
        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "zcode", "PostToolUseFailure"],
            stdinText: "{\"session_id\":\"s-zcode\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
        try expect(
            monitor.state.isActive && monitor.state.primaryAgentName == "ZCode",
            "ZCode PostToolUseFailure should keep monitor active"
        )
        _ = try runProcess(
            executable: binaryPath,
            arguments: ["--hook", "zcode", "Stop"],
            stdinText: "{\"session_id\":\"s-zcode\"}",
            environment: ["SCREENSTAY_SOCKET_PATH": sockPath]
        )
        try expect(
            waitUntil(timeout: 1.5) { !monitor.state.isActive },
            "ZCode Stop should release after debounce"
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
            AgentHookPacket(agent: .antigravity, phase: .start, sessionId: "dead-1", ownerPID: deadPID, fullyIdle: nil, timestamp: 0),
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

        // 7. Fallback session key mismatch (pid-xxx <-> real session_id) & multi-tab isolation
        let livePID1 = ProcessInfo.processInfo.processIdentifier
        let helperProc = Process()
        helperProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        helperProc.arguments = ["30"]
        try helperProc.run()
        defer {
            if helperProc.isRunning {
                helperProc.terminate()
                helperProc.waitUntilExit()
            }
        }
        let livePID2 = helperProc.processIdentifier

        let tMatch = Date()
        monitor.ingestForTesting(
            AgentHookPacket(agent: .claudeCode, phase: .start, sessionId: "pid-\(livePID1)", ownerPID: livePID1, fullyIdle: nil, timestamp: 0),
            now: tMatch
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .claudeCode, phase: .stop, sessionId: "real-500", ownerPID: livePID1, fullyIdle: nil, timestamp: 0),
            now: tMatch
        )
        monitor.sweepNow(now: tMatch.addingTimeInterval(0.35))
        try expect(!monitor.state.isActive, "Stop(real-id) must release Start(pid-xxx) lease")

        monitor.ingestForTesting(
            AgentHookPacket(agent: .claudeCode, phase: .start, sessionId: "pid-\(livePID2)", ownerPID: livePID2, fullyIdle: nil, timestamp: 0),
            now: tMatch
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .claudeCode, phase: .heartbeat, sessionId: "real-501", ownerPID: livePID2, fullyIdle: nil, timestamp: 0),
            now: tMatch.addingTimeInterval(0.1)
        )
        try expect(
            monitor.state.activeCount == 1 && monitor.state.activeSessions.first?.sessionId == "real-501",
            "Heartbeat(real-id) must migrate pid-xxx lease without duplicates"
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .claudeCode, phase: .stop, sessionId: "real-501", ownerPID: livePID2, fullyIdle: nil, timestamp: 0),
            now: tMatch.addingTimeInterval(0.2)
        )
        monitor.sweepNow(now: tMatch.addingTimeInterval(0.55))
        try expect(!monitor.state.isActive, "migrated real-id lease must release on Stop")

        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .start, sessionId: "tab-600", ownerPID: livePID1, fullyIdle: nil, timestamp: 0),
            now: tMatch
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .start, sessionId: "tab-601", ownerPID: livePID2, fullyIdle: nil, timestamp: 0),
            now: tMatch
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .stop, sessionId: "pid-\(livePID1)", ownerPID: livePID1, fullyIdle: nil, timestamp: 0),
            now: tMatch
        )
        monitor.sweepNow(now: tMatch.addingTimeInterval(0.35))
        try expect(
            monitor.state.activeCount == 1 && monitor.state.activeSessions.first?.sessionId == "tab-601",
            "Stop(pid-xxx) must release tab-600 while preserving tab-601"
        )
        monitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .sessionEnd, sessionId: "tab-601", ownerPID: livePID2, fullyIdle: nil, timestamp: 0),
            now: tMatch.addingTimeInterval(0.4)
        )
        try expect(!monitor.state.isActive, "tab-601 should be cleared")

        // 8. Default 20-minute TTL (hook + log) + dead-PID reclamation for .sessionLog + log renewal during active hook + waiting protection + post-stop cooldown
        let defaultMonitor = AgentMonitor()
        try expect(defaultMonitor.activeTTL == 1200, "default activeTTL must be 1200s (20 min)")
        try expect(defaultMonitor.logActiveTTL == 1200, "default logActiveTTL must be 1200s (20 min)")

        let logDeadProc = Process()
        logDeadProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try logDeadProc.run()
        let logDeadPID = logDeadProc.processIdentifier
        logDeadProc.waitUntilExit()

        monitor.ingestForTesting(
            AgentHookPacket(agent: .trae, phase: .start, sessionId: "log:dead-trae", ownerPID: logDeadPID, fullyIdle: nil, timestamp: 0),
            source: .sessionLog,
            now: Date()
        )
        try expect(monitor.state.isActive, ".sessionLog dead-PID session should start active")
        monitor.sweepNow(now: Date())
        try expect(!monitor.state.isActive, ".sessionLog dead ownerPID must be reclaimed on sweep")

        let coopMonitor = AgentMonitor(
            socketPath: tempRoot.appendingPathComponent("coop.sock").path,
            homeDirectory: emptyHome,
            activeTTL: 1.0,
            waitingGraceTTL: 0.4,
            stopDebounce: 0.2,
            logActiveTTL: 1.0,
            logPulseTTL: 0.4,
            sweepInterval: 0.1,
            postStopLogCooldown: 1.0,
            enableSessionWatcher: false
        )
        let tc = Date()
        coopMonitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .start, sessionId: "hook-long", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            source: .hook,
            now: tc
        )
        coopMonitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .heartbeat, sessionId: "log:rollout.jsonl", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            source: .sessionLog,
            now: tc.addingTimeInterval(0.6)
        )
        try expect(
            coopMonitor.state.activeCount == 1 && coopMonitor.state.activeSessions.first?.source == .hook,
            "sessionLog heartbeat must renew active hook without creating duplicate log session"
        )
        coopMonitor.sweepNow(now: tc.addingTimeInterval(1.1))
        try expect(coopMonitor.state.isActive, "hook session renewed by log heartbeat must still be alive at +1.1s")

        coopMonitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .waiting, sessionId: "hook-long", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            source: .hook,
            now: tc.addingTimeInterval(1.1)
        )
        coopMonitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .heartbeat, sessionId: "log:rollout.jsonl", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            source: .sessionLog,
            now: tc.addingTimeInterval(1.15)
        )
        try expect(
            coopMonitor.state.activeSessions.first?.isWaitingForUser == true,
            "sessionLog heartbeat must not clear isWaitingForUser on waiting hook"
        )

        coopMonitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .stop, sessionId: "hook-long", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            source: .hook,
            now: tc.addingTimeInterval(1.2)
        )
        coopMonitor.sweepNow(now: tc.addingTimeInterval(1.45))
        try expect(!coopMonitor.state.isActive, "hook-long should stop after debounce")

        coopMonitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .heartbeat, sessionId: "log:rollout.jsonl", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            source: .sessionLog,
            now: tc.addingTimeInterval(1.6)
        )
        try expect(!coopMonitor.state.isActive, "post-stop cooldown must suppress immediate log resurrection")

        coopMonitor.ingestForTesting(
            AgentHookPacket(agent: .codex, phase: .heartbeat, sessionId: "log:rollout.jsonl", ownerPID: 0, fullyIdle: nil, timestamp: 0),
            source: .sessionLog,
            now: tc.addingTimeInterval(2.5)
        )
        try expect(
            coopMonitor.state.isActive && coopMonitor.state.activeSessions.first?.source == .sessionLog,
            "sessionLog should work again after post-stop cooldown expires"
        )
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

        // Claude Desktop audit.jsonl & trailing metadata tolerance
        let claudeCmdQueued = Data("{\"type\":\"command_lifecycle\",\"state\":\"queued\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeCmdQueued) == .heartbeat,
            "Claude Desktop command_lifecycle queued should classify as heartbeat"
        )
        let claudeCmdStarted = Data("{\"type\":\"command_lifecycle\",\"state\":\"started\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeCmdStarted) == .heartbeat,
            "Claude Desktop command_lifecycle started should classify as heartbeat"
        )
        let claudeCmdDone = Data("{\"type\":\"command_lifecycle\",\"state\":\"completed\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeCmdDone) == .stop,
            "Claude Desktop command_lifecycle completed should classify as stop"
        )
        let claudeSysInit = Data("{\"type\":\"system\",\"subtype\":\"init\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeSysInit) == .heartbeat,
            "Claude Desktop system init should classify as heartbeat"
        )
        let claudeSysReq = Data("{\"type\":\"system\",\"subtype\":\"status\",\"status\":\"requesting\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeSysReq) == .heartbeat,
            "Claude Desktop system status requesting should classify as heartbeat"
        )
        let claudeThinking = Data("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\"}]}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeThinking) == .heartbeat,
            "Claude Desktop assistant thinking should classify as heartbeat"
        )
        let claudeResult = Data("{\"type\":\"result\",\"subtype\":\"success\",\"stop_reason\":\"end_turn\"}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeResult) == .stop,
            "Claude Desktop result success/end_turn should classify as stop"
        )
        let claudeTrailingMeta = Data("""
        {"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn"}}
        {"type":"last-prompt","lastPrompt":"hello"}
        {"type":"mode","mode":"default"}
        {"type":"cost-state","totalCost":0.01}
        """.utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .claudeCode, data: claudeTrailingMeta) == .stop,
            "Claude end_turn followed by trailing metadata lines must still classify as stop"
        )

        // Qoder / Qoder CN session transcript
        let qoderUser = Data("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .qoder, data: qoderUser) == .heartbeat,
            "Qoder user should classify as heartbeat"
        )
        let qoderTool = Data("{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\"}]}}\n".utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .qoder, data: qoderTool) == .heartbeat,
            "Qoder tool_use should classify as heartbeat"
        )
        let qoderDoneWithTrailingMeta = Data("""
        {"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}
        {"type":"active-leaf","leafUuid":"u1"}
        {"type":"last-prompt","lastPrompt":"hi"}
        {"type":"workspace-directories","directories":["/tmp"]}
        {"type":"runtime-config","model":"auto"}
        {"type":"active-leaf","leafUuid":"u2"}
        """.utf8)
        try expect(
            AgentSessionWatcher.classifyJSONLTail(agent: .qoder, data: qoderDoneWithTrailingMeta) == .stop,
            "Qoder end_turn followed by trailing metadata lines must classify as stop"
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

        // Trae / Trae CN renderer.log parser
        let traeStartEvent = AgentSessionWatcher.parseTraeRendererLogLine(
            "2026-12-03T15:10:25.223+08:00 [info] [StreamDomainService] Stream started {\"sessionId\":\"s-start\",\"userMessageId\":\"u1\"}"
        )
        try expect(traeStartEvent?.sessionId == "s-start" && traeStartEvent?.phase == .start, "Trae Stream started should parse as start")
        try expect(traeStartEvent?.timestamp != nil, "Trae ISO-8601 timestamp with fractional seconds should parse")

        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:10:25.250+08:00 [info] {tag} [stream-diagnostics][context] startStream completed {\"sessionId\":\"s-ctx\"}"
            )?.phase == .start,
            "Trae startStream completed should ignore braces before marker and parse as start"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:10:26.000+08:00 [info] [stream-diagnostics][subscription] resumeStreaming completed {\"sessionId\":\"s-res\",\"hasContext\":true}"
            )?.phase == .start,
            "Trae resumeStreaming completed with hasContext=true should parse as start"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:10:26.000+08:00 [info] [stream-diagnostics][subscription] resumeStreaming completed {\"sessionId\":\"s-res\",\"hasContext\":false}"
            ) == nil,
            "Trae resumeStreaming completed with hasContext=false must be ignored"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:00.000+08:00 [info] [PlanItemHandler] New plan item created {\"sessionId\":\"s1\",\"planItemId\":\"p1\"}"
            )?.phase == .heartbeat,
            "Trae PlanItemHandler should parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:05.000+08:00 [info] [QueuingHandler] Queuing event {\"sessionId\":\"s1\"}"
            )?.phase == .heartbeat,
            "Trae QueuingHandler Queuing event should parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:10.000+08:00 [info] [QueuingHandler] Queue ended {\"sessionId\":\"s1\"}"
            )?.phase == .heartbeat,
            "Trae QueuingHandler Queue ended should parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:15.000+08:00 [info] [SessionStatusTrace] Session status changed: {\"sessionId\":\"s1\",\"prevStatus\":3,\"nextStatus\":1}"
            ) == nil,
            "Trae transient Pending (1) status must be ignored"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:16.000+08:00 [info] [SessionStatusTrace] Session status changed: {\"sessionId\":\"s1\",\"nextStatus\":true}"
            ) == nil,
            "Trae boolean nextStatus must not coerce to status 1 or 0"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:17.000+08:00 [info] [SessionStatusTrace] Session status changed: {\"sessionId\":\"s1\",\"nextStatus\":3}"
            )?.phase == .heartbeat,
            "Trae nextStatus=3 (Running) should parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:18.000+08:00 [info] [SessionStatusTrace] Received session status update from stream: {\"sessionId\":\"s1\",\"newStatus\":8}"
            )?.phase == .waiting,
            "Trae newStatus=8 (Waiting) should parse as waiting"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:19.000+08:00 [info] [stream-diagnostics][realtime] handleSessionUpdated received {\"sessionId\":\"s1\",\"incomingStatus\":4}"
            )?.phase == .stop,
            "Trae incomingStatus=4 (Stopped) should parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:20.000+08:00 [info] [RealtimeInitService] Handle event: session_updated {\"chat_session_id\":\"s-rt\",\"status\":5,\"assistant_task_status\":\"running\"}"
            ) == TraeLogEvent(
                sessionId: "s-rt",
                phase: .heartbeat,
                timestamp: AgentSessionWatcher.parseTraeRendererLogLine(
                    "2026-12-03T15:11:20.000+08:00 [info] [QueuingHandler] Queue ended {\"sessionId\":\"s-rt\"}"
                )?.timestamp
            ),
            "Trae session_updated assistant_task_status=running should parse as heartbeat with chat_session_id"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:21.000+08:00 [info] [RealtimeInitService] Handle event: session_updated {\"chat_session_id\":\"s-rt\",\"status\":5,\"assistant_task_status\":\"finished\"}"
            )?.phase == .stop,
            "Trae session_updated assistant_task_status=finished should parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:22.000+08:00 [info] [RealtimeInitService] Handle event: session_updated {\"chat_session_id\":\"s-rt\",\"status\":6}"
            )?.phase == .stop,
            "Trae session_updated status=6 (Failed) fallback should parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:23.000+08:00 [info] [stream-diagnostics][context] finalizeStream completed {\"sessionId\":\"s1\",\"hasContextAfterFinalize\":false}"
            )?.phase == .stop,
            "Trae finalizeStream completed should parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:24.000+08:00 [info] [StreamDomainService] Stream finalized {\"sessionId\":\"s1\"}"
            )?.phase == .stop,
            "Trae Stream finalized should parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseTraeRendererLogLine(
                "2026-12-03T15:11:25.000+08:00 [info] [DataPlaneWS] heartbeat noise {\"ping\":true}"
            ) == nil,
            "Trae idle DataPlaneWS noise must be ignored"
        )
        let chunkEvents = AgentSessionWatcher.parseTraeRendererLogChunk("""
        2026-12-03T15:12:00.000+08:00 [info] [DataPlaneWS] noise {}
        2026-12-03T15:12:01.000+08:00 [info] [StreamDomainService] Stream started {"sessionId":"chunk-1"}
        2026-12-03T15:12:02.000+08:00 [info] [stream-diagnostics][transport-end] onCancel reached core {"sessionId":"chunk-1"}
        """)
        try expect(
            chunkEvents.map(\.phase) == [.start, .stop] && chunkEvents.map(\.sessionId) == ["chunk-1", "chunk-1"],
            "Trae chunk parser should preserve ordered events and skip noise"
        )

        // DoubaoWork saman_frontend log parser
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/190903.739867:INFO:FRONTEND(0)] [neotix]  \"Event: agent_runtime_chat_cmd_delivery {\"phase\":\"raw_received\",\"channel\":\"chat_long_link\",\"receivedAtMs\":1796555343718,\"cmd\":50001}\", source:  (0)"
            ) == nil,
            "DoubaoWork raw_received must be ignored"
        )
        let doubaoStart = AgentSessionWatcher.parseDoubaoFrontendLogLine(
            "[14405:4349858:1206/190904.223770:INFO:FRONTEND(0)] [neotix]  \"Event: agent_runtime_chat_cmd_delivery {\"phase\":\"payload_extracted\",\"channel\":\"chat_long_link\",\"receivedAtMs\":1796555344223,\"cmdType\":10029,\"agent_type\":\"main_agent\",\"task_id\":\"task-db-1\",\"agent_id\":\"task-db-1\"}\", source:  (0)"
        )
        try expect(
            doubaoStart?.sessionId == "task-db-1" && doubaoStart?.phase == .start && doubaoStart?.timestamp != nil,
            "DoubaoWork cmdType=10029 must parse as start with timestamp"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/190905.000000:INFO:FRONTEND(0)] [neotix]  \"Event: agent_runtime_chat_cmd_delivery {\"phase\":\"payload_extracted\",\"cmdType\":50002,\"task_id\":\"task-db-1\"}\", source:  (0)"
            ) == nil,
            "DoubaoWork cmdType=50002 must be ignored"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/190910.000000:INFO:FRONTEND(0)] [neotix]  \"Event: agent_sandbox_toolcall_exec {\"agentId\":\"task-db-1\",\"toolName\":\"Bash\",\"status\":\"start\"}\", source:  (0)"
            )?.phase == .heartbeat,
            "DoubaoWork INFO agent_sandbox_toolcall_exec start must parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/190911.000000:ERROR:FRONTEND(0)] [neotix]  \"Event: agent_sandbox_toolcall_exec {\"agentId\":\"task-db-1\",\"toolName\":\"Bash\",\"status\":\"error\"}\", source:  (0)"
            ) == nil,
            "DoubaoWork ERROR agent_sandbox_toolcall_exec must be ignored"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/190912.000000:INFO:FRONTEND(0)] [neotix]  \"Event: cua_agent_tool_call_delivery {\"kind\":\"sandbox_sse_tool_result_uploaded\",\"agentId\":\"task-db-1\"}\", source:  (0)"
            )?.phase == .heartbeat,
            "DoubaoWork cua_agent_tool_call_delivery uploaded must parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/190912.100000:INFO:FRONTEND(0)] [neotix]  \"Event: cua_agent_tool_call_delivery {\"kind\":\"sandbox_sse_tool_result_upload_failed\",\"agentId\":\"task-db-1\"}\", source:  (0)"
            ) == nil,
            "DoubaoWork upload_failed must be ignored"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/191022.833293:INFO:FRONTEND(0)] [neotix]  \"Event: cua_native_tool_call_abort_summary {\"agentId\":\"task-db-1\",\"reason\":\"agent_finished\",\"cancelScope\":\"instance\"}\", source:  (0)"
            )?.phase == .stop,
            "DoubaoWork abort_summary agent_finished must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/191022.840000:INFO:FRONTEND(0)] [neotix]  \"Event: cua_native_tool_call_abort_summary {\"agentId\":\"task-db-1\",\"reason\":\"backend_terminal\",\"cancelScope\":\"instance\"}\", source:  (0)"
            )?.phase == .stop,
            "DoubaoWork abort_summary backend_terminal must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/191023.305660:INFO:FRONTEND(0)] [neotix]  \"Event: agent_runtime_chat_cmd_delivery {\"phase\":\"payload_extracted\",\"cmdType\":10030,\"task_id\":\"task-db-1\",\"agent_id\":\"task-db-1\"}\", source:  (0)"
            )?.phase == .stop,
            "DoubaoWork cmdType=10030 must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/175703.779696:INFO:FRONTEND(0)] [neotix] [office-api-logger] [page_load_metrics][doubaowork-chat] {}, source:  (0)"
            ) == nil,
            "DoubaoWork page_load_metrics noise must be ignored"
        )
        try expect(
            AgentSessionWatcher.parseDoubaoFrontendLogLine(
                "[14405:4349858:1206/175722.882583:INFO:FRONTEND(0)] [neotix]  \"Event: local_file_background_chat_cmd_fws_guard {\"readyState\":1,\"phase\":\"keepalive_probe_triggered\"}\", source:  (0)"
            ) == nil,
            "DoubaoWork fws_guard noise must be ignored"
        )

        // Gemini Desktop diagnostic log parser (local tool events only; cloud chat markers never heartbeat)
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261220-143500.123 [RemoteControl] Starting remote tool session"
            ) == nil,
            "Gemini Starting remote tool session must be ignored"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261220-143501.456 [App] Activity assertion updated: preventSleep=false"
            ) == nil,
            "Gemini activity assertion log must be ignored"
        )
        let geminiToolStart = AgentSessionWatcher.parseGeminiDiagnosticLogLine(
            "20261221-152418.054 [RemoteControl] Received tool call: list_dir"
        )
        try expect(
            geminiToolStart?.phase == .heartbeat && geminiToolStart?.timestamp != nil,
            "Gemini Received tool call must parse as heartbeat with timestamp"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152418.060 [ClientTools] handleRobinOpRequest id=1"
            )?.phase == .heartbeat,
            "Gemini handleRobinOpRequest must parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152418.070 [ClientTools] Executing function call (view_file)"
            )?.phase == .heartbeat,
            "Gemini Executing function call must parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152418.080 [ClientTools] Sending RobinOpResult id=1"
            )?.phase == .heartbeat,
            "Gemini Sending RobinOpResult must parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152418.090 [RemoteControl] Sent tool result"
            )?.phase == .heartbeat,
            "Gemini Sent tool result must parse as heartbeat"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152813.000 [RemoteControl] Session complete, closing stream"
            )?.phase == .stop,
            "Gemini Session complete must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152813.100 [RemoteControl/proactiveStream] Session ended, no reconnection needed"
            )?.phase == .stop,
            "Gemini Session ended must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-160445.000 [RemoteControl] Explicitly stopping session for key: c_1"
            )?.phase == .stop,
            "Gemini Explicitly stopping session must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-160445.010 [RemoteControl/proactiveStream] Session cancelled or superseded"
            )?.phase == .stop,
            "Gemini Session cancelled must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152817.000 [Stream] isMessageTreeCompleted=true"
            )?.phase == .stop,
            "Gemini isMessageTreeCompleted=true must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152817.500 ClientGenerateResponseStream.endOfData"
            )?.phase == .stop,
            "Gemini ClientGenerateResponseStream.endOfData must parse as stop"
        )
        try expect(
            AgentSessionWatcher.parseGeminiDiagnosticLogLine(
                "20261221-152818.000 [Stream] ProcessQuery complete"
            )?.phase == .stop,
            "Gemini ProcessQuery complete must parse as stop"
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

        // Printable ASCII assertionReason guarantees (prevents pmset named: "")
        let isASCII: (String) -> Bool = { text in
            !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
        }
        let multiSameAgent = AgentMonitorState(activeSessions: [
            AgentSessionInfo(agent: .antigravity, sessionId: "a1", ownerPID: 0, source: .hook, startedAt: now, lastActivityAt: now, expiresAt: now.addingTimeInterval(60), isWaitingForUser: false, pendingStopAt: nil),
            AgentSessionInfo(agent: .antigravity, sessionId: "a2", ownerPID: 0, source: .hook, startedAt: now, lastActivityAt: now, expiresAt: now.addingTimeInterval(60), isWaitingForUser: false, pendingStopAt: nil)
        ])
        let multiAgentDecision = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(),
            agentDetectionEnabled: true,
            agentPowerPolicy: .displayAndSystem,
            agentState: multiSameAgent,
            powerMode: .displayAndSystem,
            powerError: nil
        )
        try expect(
            isASCII(multiAgentDecision.assertionReason) && multiAgentDecision.assertionReason.contains("Antigravity (2 tasks)"),
            "multi-task assertionReason must be printable ASCII: \(multiAgentDecision.assertionReason)"
        )

        let cjkMediaDecision = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(isPlaying: true, source: "网易云音乐", audioActive: false, nowPlayingActive: true),
            agentDetectionEnabled: true,
            agentPowerPolicy: .displayAndSystem,
            agentState: AgentMonitorState(),
            powerMode: .displayAndSystem,
            powerError: nil
        )
        try expect(
            isASCII(cjkMediaDecision.assertionReason) && cjkMediaDecision.assertionReason == "ScreenStay: media is playing",
            "CJK media source must fall back to ASCII assertionReason: \(cjkMediaDecision.assertionReason)"
        )

        let geminiState = AgentMonitorState(activeSessions: [
            AgentSessionInfo(agent: .gemini, sessionId: "log:gemini-local", ownerPID: 0, source: .sessionLog, startedAt: now, lastActivityAt: now, expiresAt: now.addingTimeInterval(60), isWaitingForUser: false, pendingStopAt: nil)
        ])
        let geminiDecision = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(),
            agentDetectionEnabled: true,
            agentPowerPolicy: .displayAndSystem,
            agentState: geminiState,
            powerMode: .displayAndSystem,
            powerError: nil
        )
        try expect(
            geminiDecision.menuTitle.contains("Gemini")
                && isASCII(geminiDecision.assertionReason)
                && geminiDecision.assertionReason.contains("Gemini"),
            "Gemini menuTitle/assertionReason mismatch: title=\(geminiDecision.menuTitle) reason=\(geminiDecision.assertionReason)"
        )

        let doubaoState = AgentMonitorState(activeSessions: [
            AgentSessionInfo(agent: .doubaoWork, sessionId: "log:t1", ownerPID: 0, source: .sessionLog, startedAt: now, lastActivityAt: now, expiresAt: now.addingTimeInterval(60), isWaitingForUser: false, pendingStopAt: nil)
        ])
        let doubaoDecision = KeepAwakeCoordinator.evaluate(
            enabled: true,
            nowPlayingOnly: true,
            isNowPlayingAvailable: true,
            mediaState: MediaState(),
            agentDetectionEnabled: true,
            agentPowerPolicy: .displayAndSystem,
            agentState: doubaoState,
            powerMode: .displayAndSystem,
            powerError: nil
        )
        try expect(
            doubaoDecision.menuTitle.contains("豆包工作")
                && isASCII(doubaoDecision.assertionReason)
                && doubaoDecision.assertionReason.contains("DoubaoWork"),
            "DoubaoWork menuTitle/assertionReason mismatch: title=\(doubaoDecision.menuTitle) reason=\(doubaoDecision.assertionReason)"
        )

        try expect(
            PowerController.sanitizeAssertionReason("纯中文") == "ScreenStay: active",
            "pure non-ASCII assertionReason should fall back to ScreenStay: active"
        )

        let livePower = PowerController()
        defer { livePower.release() }
        livePower.apply(mode: .systemOnly, reason: "ScreenStay: agent running (Antigravity（2 个任务）)")
        try expect(livePower.isHeld, "live PowerController should acquire systemOnly assertion")
        let pmsetRes = try runProcess(executable: "/usr/bin/pmset", arguments: ["-g", "assertions"])
        let ownPIDPrefix = "pid \(getpid())("
        let ownLines = pmsetRes.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.contains(ownPIDPrefix) }
        try expect(!ownLines.isEmpty, "pmset should report assertion for current test PID")
        for line in ownLines {
            try expect(!line.contains("named: \"\""), "pmset assertion name must not be empty: \(line)")
            try expect(line.contains("named: \"ScreenStay:"), "pmset assertion name missing prefix: \(line)")
        }
    }

    private static func testLiveFSEventsWatcher(tempRoot: URL) throws {
        let fsHome = tempRoot.appendingPathComponent("fs-home")
        let dshDir = fsHome.appendingPathComponent(".dsh/sessions")
        try FileManager.default.createDirectory(at: dshDir, withIntermediateDirectories: true)

        let traeWindowDir = fsHome.appendingPathComponent("Library/Application Support/Trae CN/logs/20261203T150000/window1")
        try FileManager.default.createDirectory(at: traeWindowDir, withIntermediateDirectories: true)
        let traeLogFile = traeWindowDir.appendingPathComponent("renderer.log")
        try Data("""
        2026-12-03T15:00:00.000+08:00 [info] [StreamDomainService] Stream started {"sessionId":"seed-ignored"}
        2026-12-03T15:00:01.000+08:00 [info] [DataPlaneWS] initial noise {"ok":true}

        """.utf8).write(to: traeLogFile)

        let claudeDesktopDir = fsHome.appendingPathComponent("Library/Application Support/Claude-3p/local-agent-mode-sessions/acct/org/sess1")
        try FileManager.default.createDirectory(at: claudeDesktopDir, withIntermediateDirectories: true)

        let geminiLogDir = fsHome.appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Logs")
        try FileManager.default.createDirectory(at: geminiLogDir, withIntermediateDirectories: true)
        let geminiLogFile = geminiLogDir.appendingPathComponent("diagnostic20261221-test.log")
        try Data("""
        20261221-150000.000 [RemoteControl] Received tool call: list_dir

        """.utf8).write(to: geminiLogFile)

        let doubaoLogDir = fsHome.appendingPathComponent("Library/Application Support/DoubaoWork/sdk_storage/log")
        try FileManager.default.createDirectory(at: doubaoLogDir, withIntermediateDirectories: true)
        let doubaoLogFile = doubaoLogDir.appendingPathComponent("saman_frontend_2026.1206.1.log")
        try Data("""
        [14405:4349858:1206/175700.000000:INFO:FRONTEND(0)] [neotix]  "Event: agent_runtime_chat_cmd_delivery {"phase":"payload_extracted","cmdType":10029,"task_id":"seed-ignored"}", source:  (0)

        """.utf8).write(to: doubaoLogFile)

        let sockPath = tempRoot.appendingPathComponent("fs.sock").path
        let monitor = AgentMonitor(
            socketPath: sockPath,
            homeDirectory: fsHome,
            enableSessionWatcher: true
        )
        monitor.start()
        defer { monitor.stop() }

        try expect(monitor.watchedAgents.contains(.deepseekHarness), "FSEvents watcher should detect .dsh/sessions")
        try expect(monitor.watchedAgents.contains(.trae), "FSEvents watcher should detect Trae CN logs")
        try expect(monitor.watchedAgents.contains(.claudeCode), "FSEvents watcher should detect Claude Desktop sessions")
        try expect(monitor.watchedAgents.contains(.gemini), "FSEvents watcher should detect Gemini Desktop logs")
        try expect(monitor.watchedAgents.contains(.doubaoWork), "FSEvents watcher should detect DoubaoWork logs")
        try expect(!monitor.state.isActive, "pre-existing Trae/Gemini/DoubaoWork log lines before EOF seed must not activate keep-awake")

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
            waitUntil(timeout: 6.0) { !monitor.state.isActive },
            "FSEvents watcher did not release on DSH turn/end"
        )

        let traeHandle = try FileHandle(forWritingTo: traeLogFile)
        defer { try? traeHandle.close() }
        try traeHandle.seekToEnd()
        try traeHandle.write(contentsOf: Data("""
        2026-12-03T15:10:00.000+08:00 [info] [DataPlaneWS] idle heartbeat {"ok":true}
        2026-12-03T15:10:01.000+08:00 [info] browser round_status {"idle":true}

        """.utf8))
        Thread.sleep(forTimeInterval: 0.4)
        try expect(!monitor.state.isActive, "Trae idle renderer.log noise must not trigger keep-awake")

        try traeHandle.write(contentsOf: Data("2026-12-03T15:10:10.000+08:00 [info] [StreamDomainService] Stream started {\"sessionId\":\"trae-live-1\"}\n".utf8))
        try expect(
            waitUntil(timeout: 4.0) {
                monitor.state.isActive && monitor.state.primaryAgentName == "Trae / Trae CN"
            },
            "FSEvents/vnode watcher did not pick up Trae CN Stream started"
        )

        try traeHandle.write(contentsOf: Data("""
        2026-12-03T15:10:20.000+08:00 [info] [QueuingHandler] Queuing event {"sessionId":"trae-live-1"}
        2026-12-03T15:10:21.000+08:00 [info] [StreamDomainService] Stream finalized {"sessionId":"trae-other"}

        """.utf8))
        Thread.sleep(forTimeInterval: 0.4)
        try expect(
            monitor.state.isActive && monitor.state.primaryAgentName == "Trae / Trae CN",
            "Trae stop for another session must not clear active trae-live-1"
        )

        try traeHandle.write(contentsOf: Data("2026-12-03T15:10:30.000+08:00 [info] [stream-diagnostics][context] finalizeStream completed {\"sessionId\":\"trae-live-1\",\"hasContextAfterFinalize\":false}\n".utf8))

        try expect(
            waitUntil(timeout: 6.0) { !monitor.state.isActive },
            "FSEvents/vnode watcher did not release on Trae CN finalizeStream completed"
        )

        // Newly created window2/renderer.log after monitor.start() must also attach vnode watcher for unclosed writes
        let traeWin2Dir = fsHome.appendingPathComponent("Library/Application Support/Trae CN/logs/20261203T150000/window2")
        try FileManager.default.createDirectory(at: traeWin2Dir, withIntermediateDirectories: true)
        let traeWin2Log = traeWin2Dir.appendingPathComponent("renderer.log")
        FileManager.default.createFile(atPath: traeWin2Log.path, contents: Data())
        let win2Handle = try FileHandle(forWritingTo: traeWin2Log)
        defer { try? win2Handle.close() }
        try win2Handle.write(contentsOf: Data("2026-12-03T15:11:00.000+08:00 [info] [stream-diagnostics][context] startStream completed {\"sessionId\":\"trae-win2\"}\n".utf8))
        try expect(
            waitUntil(timeout: 4.0) {
                monitor.state.isActive && monitor.state.primaryAgentName == "Trae / Trae CN"
            },
            "watcher did not pick up newly created Trae window2/renderer.log"
        )

        try win2Handle.write(contentsOf: Data("2026-12-03T15:11:10.000+08:00 [info] [StreamDomainService] Stream finalized {\"sessionId\":\"trae-win2\"}\n".utf8))
        try expect(
            waitUntil(timeout: 6.0) { !monitor.state.isActive },
            "vnode watcher did not release unclosed write on newly created window2/renderer.log"
        )

        // Claude Desktop Cowork audit.jsonl live trigger & release
        let claudeAuditFile = claudeDesktopDir.appendingPathComponent("audit.jsonl")
        try Data("{\"type\":\"command_lifecycle\",\"state\":\"started\"}\n".utf8).write(to: claudeAuditFile)
        try expect(
            waitUntil(timeout: 4.0) {
                monitor.state.isActive && monitor.state.primaryAgentName == "Claude / Claude Code"
            },
            "FSEvents watcher did not pick up Claude Desktop audit.jsonl started"
        )
        let claudeAuditHandle = try FileHandle(forWritingTo: claudeAuditFile)
        try claudeAuditHandle.seekToEnd()
        try claudeAuditHandle.write(contentsOf: Data("{\"type\":\"command_lifecycle\",\"state\":\"completed\"}\n".utf8))
        try claudeAuditHandle.close()
        try expect(
            waitUntil(timeout: 6.0) { !monitor.state.isActive },
            "FSEvents watcher did not release on Claude Desktop audit.jsonl completed"
        )

        // Gemini Desktop diagnostic*.log: cloud-only lines ignored, local tool call activates, completion releases
        let geminiHandle = try FileHandle(forWritingTo: geminiLogFile)
        defer { try? geminiHandle.close() }
        try geminiHandle.seekToEnd()
        try geminiHandle.write(contentsOf: Data("""
        20261221-160000.000 [RemoteControl] Starting remote tool session
        20261221-160001.000 [Stream] isMessageTreeCompleted=true
        20261221-160001.100 ClientGenerateResponseStream.endOfData

        """.utf8))
        Thread.sleep(forTimeInterval: 0.4)
        try expect(!monitor.state.isActive, "Gemini cloud-only chat lines must not trigger keep-awake")

        try geminiHandle.write(contentsOf: Data("20261221-160100.000 [RemoteControl] Received tool call: view_file\n".utf8))
        try expect(
            waitUntil(timeout: 4.0) {
                monitor.state.isActive && monitor.state.primaryAgentName == "Gemini"
            },
            "FSEvents/vnode watcher did not pick up Gemini local tool call"
        )

        try geminiHandle.write(contentsOf: Data("20261221-160110.000 [RemoteControl] Session complete, closing stream\n".utf8))
        try expect(
            waitUntil(timeout: 6.0) { !monitor.state.isActive },
            "Gemini Session complete must release keep-awake"
        )

        // DoubaoWork saman_frontend_*.log live trigger, heartbeat, stop & late-event suppression
        let doubaoHandle = try FileHandle(forWritingTo: doubaoLogFile)
        defer { try? doubaoHandle.close() }
        try doubaoHandle.seekToEnd()
        try doubaoHandle.write(contentsOf: Data("""
        [14405:4349858:1206/191000.000000:INFO:FRONTEND(0)] [neotix] [office-api-logger] [page_load_metrics][doubaowork-chat] {}, source:  (0)
        [14405:4349858:1206/191001.000000:INFO:FRONTEND(0)] [neotix]  "Event: local_file_background_chat_cmd_fws_guard {"readyState":1,"phase":"keepalive_probe_triggered"}", source:  (0)

        """.utf8))
        Thread.sleep(forTimeInterval: 0.4)
        try expect(!monitor.state.isActive, "DoubaoWork idle noise must not trigger keep-awake")

        try doubaoHandle.write(contentsOf: Data("[14405:4349858:1206/191010.000000:INFO:FRONTEND(0)] [neotix]  \"Event: agent_runtime_chat_cmd_delivery {\"phase\":\"payload_extracted\",\"cmdType\":10029,\"task_id\":\"db-live-1\",\"agent_id\":\"db-live-1\"}\", source:  (0)\n".utf8))
        try expect(
            waitUntil(timeout: 4.0) {
                monitor.state.isActive && monitor.state.primaryAgentName == "豆包工作"
            },
            "FSEvents/vnode watcher did not pick up DoubaoWork cmdType=10029"
        )

        try doubaoHandle.write(contentsOf: Data("[14405:4349858:1206/191015.000000:INFO:FRONTEND(0)] [neotix]  \"Event: agent_sandbox_toolcall_exec {\"agentId\":\"db-live-1\",\"toolName\":\"Bash\",\"status\":\"start\"}\", source:  (0)\n".utf8))
        Thread.sleep(forTimeInterval: 0.3)
        try expect(
            monitor.state.isActive && monitor.state.primaryAgentName == "豆包工作",
            "DoubaoWork heartbeat must keep task active"
        )

        try doubaoHandle.write(contentsOf: Data("[14405:4349858:1206/191020.000000:INFO:FRONTEND(0)] [neotix]  \"Event: agent_runtime_chat_cmd_delivery {\"phase\":\"payload_extracted\",\"cmdType\":10030,\"task_id\":\"db-live-1\",\"agent_id\":\"db-live-1\"}\", source:  (0)\n".utf8))
        try expect(
            waitUntil(timeout: 6.0) { !monitor.state.isActive },
            "DoubaoWork cmdType=10030 must release keep-awake"
        )

        // Late tool upload/error for the same stopped task must NOT resurrect it
        try doubaoHandle.write(contentsOf: Data("""
        [14405:4349858:1206/191021.000000:INFO:FRONTEND(0)] [neotix]  "Event: cua_agent_tool_call_delivery {"kind":"sandbox_sse_tool_result_uploaded","agentId":"db-live-1"}", source:  (0)
        [14405:4349858:1206/191021.100000:ERROR:FRONTEND(0)] [neotix]  "Event: agent_sandbox_toolcall_exec {"agentId":"db-live-1","toolName":"Bash","status":"error"}", source:  (0)

        """.utf8))
        Thread.sleep(forTimeInterval: 0.4)
        try expect(!monitor.state.isActive, "late DoubaoWork tool upload/error after stop must not resurrect task")

        // Qoder CN projects/*.jsonl live trigger & release
        let qoderProjectDir = fsHome.appendingPathComponent(".qoder-cn/projects/workspace")
        try FileManager.default.createDirectory(at: qoderProjectDir, withIntermediateDirectories: true)
        monitor.stop()
        monitor.start()
        try expect(monitor.watchedAgents.contains(.qoder), "FSEvents watcher should detect .qoder-cn/projects")
        let qoderSessionFile = qoderProjectDir.appendingPathComponent("qoder-live.jsonl")
        try Data("{\"type\":\"user\",\"message\":{\"role\":\"user\"}}\n".utf8).write(to: qoderSessionFile)
        try expect(
            waitUntil(timeout: 4.0) {
                monitor.state.isActive && monitor.state.primaryAgentName == "Qoder / Qoder CN"
            },
            "FSEvents watcher did not pick up Qoder CN session start"
        )
        let qoderHandle = try FileHandle(forWritingTo: qoderSessionFile)
        try qoderHandle.seekToEnd()
        try qoderHandle.write(contentsOf: Data("""
        {"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn"}}
        {"type":"last-prompt","lastPrompt":"done"}
        {"type":"active-leaf","leafUuid":"leaf-1"}

        """.utf8))
        try qoderHandle.close()
        try expect(
            waitUntil(timeout: 6.0) { !monitor.state.isActive },
            "FSEvents watcher did not release on Qoder CN end_turn"
        )
    }
}
