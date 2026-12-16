import AppKit
import Foundation

private let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.first == "--hook" {
    exit(AgentHookCLI.run(arguments: Array(arguments.dropFirst())))
}

private func parsedHomeDirectory(from args: [String]) -> URL {
    if let index = args.firstIndex(of: "--home"),
       args.indices.contains(index + 1) {
        let path = (args[index + 1] as NSString).expandingTildeInPath
        return URL(fileURLWithPath: path)
    }
    return FileManager.default.homeDirectoryForCurrentUser
}

private enum AgentTargetSelection {
    case all
    case single(AgentKind)
    case invalid(String)
}

private func exitWithUnknownAgent(_ unknown: String) -> Never {
    let valid = AgentKind.allCases.map(\.cliName).joined(separator: ", ")
    fputs("error=unknown agent: \(unknown) (valid: \(valid))\n", stderr)
    exit(1)
}

private func parsedAgentTarget(after flag: String, in args: [String]) -> AgentTargetSelection {
    guard let index = args.firstIndex(of: flag),
          args.indices.contains(index + 1) else {
        return .all
    }
    let next = args[index + 1]
    if next.hasPrefix("--") || next.lowercased() == "all" {
        return .all
    }
    if let agent = AgentKind.parse(next) {
        return .single(agent)
    }
    return .invalid(next)
}

if arguments.contains("--version") {
    print("ScreenStay \(AppVersion.shortVersion) (Build \(AppVersion.buildNumber))")
    exit(0)
}

if arguments.contains("--selftest-agents") {
    let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
    exit(AgentSelfTest.run(binaryPath: executable))
}

if arguments.contains("--agents") {
    let home = parsedHomeDirectory(from: arguments)
    let installer = AgentHookInstaller(homeDirectory: home)
    for status in installer.allStatuses() {
        print(
            "\(status.agent.cliName)\t" +
            "name=\(status.agent.displayName)\t" +
            "detected=\(status.detected)\t" +
            "hook=\(status.hookInstalled)\t" +
            "repair=\(status.hookNeedsRepair)\t" +
            "log=\(status.sessionLogAvailable)\t" +
            "status=\(status.modeDescription)\t" +
            "config=\(status.configPath)"
        )
    }
    exit(0)
}

if arguments.contains("--install-agent-hooks") {
    let home = parsedHomeDirectory(from: arguments)
    let installer = AgentHookInstaller(homeDirectory: home)
    switch parsedAgentTarget(after: "--install-agent-hooks", in: arguments) {
    case .single(let singleAgent):
        do {
            let result = try installer.install(agent: singleAgent)
            print("installed\t\(result.agent.cliName)\t\(result.configPath)")
            if let snippet = result.yamlSnippet {
                print("cordis.patch.yml snippet:\n\(snippet)")
            }
            exit(0)
        } catch {
            fputs("error=\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    case .all:
        let outcome = installer.installAllDetected()
        for item in outcome.installed {
            print("installed\t\(item.agent.cliName)\t\(item.configPath)")
            if let snippet = item.yamlSnippet {
                print("cordis.patch.yml snippet:\n\(snippet)")
            }
        }
        for (agent, err) in outcome.errors {
            fputs("error\t\(agent.cliName)\t\(err.localizedDescription)\n", stderr)
        }
        exit(outcome.errors.isEmpty ? 0 : 1)
    case .invalid(let unknown):
        exitWithUnknownAgent(unknown)
    }
}

if arguments.contains("--uninstall-agent-hooks") {
    let home = parsedHomeDirectory(from: arguments)
    let installer = AgentHookInstaller(homeDirectory: home)
    switch parsedAgentTarget(after: "--uninstall-agent-hooks", in: arguments) {
    case .single(let singleAgent):
        do {
            let removed = try installer.uninstall(agent: singleAgent)
            print("\(removed ? "removed" : "unchanged")\t\(singleAgent.cliName)")
            exit(0)
        } catch {
            fputs("error=\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    case .all:
        let outcome = installer.uninstallAll()
        for agent in outcome.removed {
            print("removed\t\(agent.cliName)")
        }
        for (agent, err) in outcome.errors {
            fputs("error\t\(agent.cliName)\t\(err.localizedDescription)\n", stderr)
        }
        exit(outcome.errors.isEmpty ? 0 : 1)
    case .invalid(let unknown):
        exitWithUnknownAgent(unknown)
    }
}

if arguments.contains("--login-status") {
    let manager = LoginItemManager()
    print(manager.debugDescription)
    exit(0)
}

if arguments.contains("--enable-login") {
    let manager = LoginItemManager()
    do {
        let needsApproval = try manager.setEnabled(true)
        print("status=\(manager.statusName) needsApproval=\(needsApproval)")
        exit(needsApproval ? 2 : 0)
    } catch {
        fputs("error=\(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

if arguments.contains("--disable-login") {
    let manager = LoginItemManager()
    do {
        _ = try manager.setEnabled(false)
        print("status=\(manager.statusName)")
        exit(0)
    } catch {
        fputs("error=\(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

if arguments.contains("--nowplaying") {
    let perlProbe = PerlNowPlayingProbe()
    print("perlAvailable=\(perlProbe.isAvailable)")
    print("perlIsPlaying=\(perlProbe.isPlaying().map(String.init) ?? "unknown")")

    let reader = JXANowPlayingReader()
    if let snapshot = reader.read() {
        print("source=jxa")
        print("isPlaying=\(snapshot.isPlaying)")
        print("playbackRate=\(snapshot.playbackRate)")
        print("app=\(snapshot.appName ?? "-")")
        print("title=\(snapshot.title ?? "-")")
        print("pid=\(snapshot.pid ?? -1)")
        print("bundle=\(snapshot.bundleIdentifier ?? "-")")
        print("metadataPlaying=\(snapshot.metadataSaysPlaying.map(String.init) ?? "unknown")")
        let processOutput = AudioProcessActivityDetector().isOutputRunning(
            pid: snapshot.pid,
            bundleIdentifier: snapshot.bundleIdentifier
        )
        print("processAudio=\(processOutput.map(String.init) ?? "unknown")")
    } else {
        print("source=jxa-unavailable")
    }

    let available = ScreenStayNowPlayingRequestAvailable()
    print("requestAPI=\(available)")
    print("isPlaying=\(ScreenStayNowPlayingIsPlaying())")
    print("playbackState=\(ScreenStayNowPlayingPlaybackState())")
    print("app=\(ScreenStayNowPlayingApplicationName() ?? "-")")
    print("bundle=\(ScreenStayNowPlayingBundleIdentifier() ?? "-")")
    print("requestState=\(ScreenStayNowPlayingRequestPlaybackState())")
    print("requestIsPlaying=\(ScreenStayNowPlayingRequestIsPlaying())")
    print("requestRate=\(ScreenStayNowPlayingRequestPlaybackRate())")
    exit(0)
}

if arguments.contains("--blockers") {
    guard let blockers = SleepBlockerMonitor().currentBlockers() else {
        print("unavailable")
        exit(1)
    }
    if blockers.isEmpty {
        print("none")
    } else {
        for blocker in blockers {
            let types = blocker.assertionTypes.sorted().joined(separator: ",")
            print("\(blocker.name)\tpid=\(blocker.pid)\ttypes=\(types)")
        }
    }
    exit(0)
}

if arguments.contains("--diagnose") {
    var seconds: TimeInterval = 8
    if let index = arguments.firstIndex(of: "--diagnose"),
       arguments.indices.contains(index + 1),
       let value = TimeInterval(arguments[index + 1]) {
        seconds = max(1, min(value, 120))
    }
    Diagnostics.run(seconds: seconds)
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
