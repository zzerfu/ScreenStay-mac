import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Keys {
        static let enabled = "enabled"
        static let nowPlayingOnly = "nowPlayingOnly"
        static let agentDetectionEnabled = "agentDetectionEnabled"
        static let agentPowerPolicy = "agentPowerPolicy"
    }

    private let defaults = UserDefaults.standard
    private let power = PowerController()
    private let monitor = MediaMonitor()
    private let agentMonitor = AgentMonitor()
    private let hookInstaller = AgentHookInstaller()
    private let loginItem = LoginItemManager()
    private let sleepBlockerMonitor = SleepBlockerMonitor()

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let agentSubmenu = NSMenu()
    private var statusTitleItem: NSMenuItem!
    private var statusDetailItem: NSMenuItem!
    private var blockerHeaderItem: NSMenuItem!
    private var blockerItems: [NSMenuItem] = []
    private var enabledItem: NSMenuItem!
    private var nowPlayingOnlyItem: NSMenuItem!
    private var agentDetectionItem: NSMenuItem!
    private var agentSubmenuItem: NSMenuItem!
    private var loginItemMenuItem: NSMenuItem!
    private var approvalItem: NSMenuItem!

    private var enabled = true
    private var nowPlayingOnly = true
    private var agentDetectionEnabled = true
    private var agentPowerPolicy: AgentPowerPolicy = .displayAndSystem
    private var mediaState = MediaState()
    private var agentState = AgentMonitorState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.applicationIconImage = NSImage(named: "AppIcon")

        if defaults.object(forKey: Keys.enabled) != nil {
            enabled = defaults.bool(forKey: Keys.enabled)
        } else {
            enabled = true
            defaults.set(true, forKey: Keys.enabled)
        }

        if defaults.object(forKey: Keys.nowPlayingOnly) != nil {
            nowPlayingOnly = defaults.bool(forKey: Keys.nowPlayingOnly)
        } else {
            nowPlayingOnly = true
            defaults.set(true, forKey: Keys.nowPlayingOnly)
        }
        monitor.nowPlayingOnly = nowPlayingOnly

        if defaults.object(forKey: Keys.agentDetectionEnabled) != nil {
            agentDetectionEnabled = defaults.bool(forKey: Keys.agentDetectionEnabled)
        } else {
            agentDetectionEnabled = true
            defaults.set(true, forKey: Keys.agentDetectionEnabled)
        }

        if let rawPolicy = defaults.string(forKey: Keys.agentPowerPolicy),
           let parsedPolicy = AgentPowerPolicy(rawValue: rawPolicy) {
            agentPowerPolicy = parsedPolicy
        } else {
            agentPowerPolicy = .displayAndSystem
            defaults.set(agentPowerPolicy.rawValue, forKey: Keys.agentPowerPolicy)
        }

        configureStatusItem()
        configureMenu()

        monitor.onUpdate = { [weak self] state in
            guard let self else { return }
            self.mediaState = state
            self.applyState()
        }
        agentMonitor.onUpdate = { [weak self] state in
            guard let self else { return }
            self.agentState = state
            self.applyState()
        }

        monitor.start()
        if agentDetectionEnabled {
            agentMonitor.start()
        }
        applyState()

        let staleAgents = hookInstaller.agentsNeedingHookRepair()
        if !staleAgents.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.promptRepairStaleHooks(agents: staleAgents)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
        agentMonitor.stop()
        power.release()
    }

    func menuWillOpen(_ menu: NSMenu) {
        // Reflect changes made in System Settings while the app was idle.
        refreshMenu()
    }

    // MARK: - Status item

    private func configureStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    /// Left click toggles immediately. Right click (or Control-click) opens the
    /// settings menu, which also contains the same toggle for discoverability.
    @objc private func statusItemClicked(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        let event = NSApp.currentEvent
        let secondaryClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true

        if secondaryClick {
            refreshMenu()
            if let window = button.window {
                let buttonRect = button.convert(button.bounds, to: nil)
                let screenRect = window.convertToScreen(buttonRect)
                menu.popUp(
                    positioning: nil,
                    at: NSPoint(x: screenRect.minX, y: screenRect.minY - 4),
                    in: nil
                )
            }
        } else {
            toggleEnabled(nil)
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }

        let symbol = NSImage(
            systemSymbolName: "display",
            accessibilityDescription: "ScreenStay"
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        )
        symbol?.isTemplate = true

        if enabled {
            button.image = symbol
        } else if let symbol {
            button.image = dimmed(symbol)
        }

        let decision = evaluateDecision()

        if let dotColor = color(for: decision.dotTone) {
            let dot = NSAttributedString(
                string: " ●",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 8, weight: .bold),
                    .foregroundColor: dotColor,
                    .baselineOffset: 1.0
                ]
            )
            button.attributedTitle = dot
        } else {
            button.attributedTitle = NSAttributedString(string: "")
        }

        button.toolTip = decision.tooltipText
        button.setAccessibilityLabel(decision.tooltipText)
    }

    private func color(for tone: StatusDotTone?) -> NSColor? {
        switch tone {
        case .green:
            return .systemGreen
        case .blue:
            return .systemBlue
        case .orange:
            return .systemOrange
        case nil:
            return nil
        }
    }

    private func dimmed(_ image: NSImage) -> NSImage {
        guard image.size.width > 0, image.size.height > 0 else { return image }
        let result = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.35)
            return true
        }
        result.isTemplate = true
        return result
    }

    private func evaluateDecision() -> KeepAwakeDecision {
        KeepAwakeCoordinator.evaluate(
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
    }

    // MARK: - Menu

    private func configureMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        statusTitleItem = disabledItem()
        statusDetailItem = disabledItem()
        blockerHeaderItem = disabledItem()

        enabledItem = NSMenuItem(
            title: "保持屏幕常亮",
            action: #selector(toggleEnabled(_:)),
            keyEquivalent: ""
        )
        enabledItem.target = self

        nowPlayingOnlyItem = NSMenuItem(
            title: "仅系统媒体播放时触发",
            action: #selector(toggleNowPlayingOnly(_:)),
            keyEquivalent: ""
        )
        nowPlayingOnlyItem.target = self
        nowPlayingOnlyItem.toolTip = "开启后只响应 macOS 右上角播放列表中的媒体，忽略提示音"

        agentDetectionItem = NSMenuItem(
            title: "检测 AI Agent 任务",
            action: #selector(toggleAgentDetection(_:)),
            keyEquivalent: ""
        )
        agentDetectionItem.target = self
        agentDetectionItem.toolTip = "检测到 AI Agent 正在执行任务时保持不熄屏，结束后自动交还系统"

        agentSubmenu.autoenablesItems = false
        agentSubmenuItem = NSMenuItem(
            title: "AI Agent 接入管理",
            action: nil,
            keyEquivalent: ""
        )
        agentSubmenuItem.submenu = agentSubmenu

        loginItemMenuItem = NSMenuItem(
            title: "开机自动启动",
            action: #selector(toggleLoginItem(_:)),
            keyEquivalent: ""
        )
        loginItemMenuItem.target = self

        approvalItem = NSMenuItem(
            title: "在系统设置中批准开机自启…",
            action: #selector(openLoginItemSettings(_:)),
            keyEquivalent: ""
        )
        approvalItem.target = self

        let aboutItem = NSMenuItem(
            title: "关于 ScreenStay",
            action: #selector(showAbout(_:)),
            keyEquivalent: ""
        )
        aboutItem.target = self

        let quitItem = NSMenuItem(
            title: "退出 ScreenStay",
            action: #selector(quit(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self

        menu.addItem(statusTitleItem)
        menu.addItem(statusDetailItem)
        menu.addItem(blockerHeaderItem)
        menu.addItem(.separator())
        menu.addItem(enabledItem)
        menu.addItem(nowPlayingOnlyItem)
        menu.addItem(agentDetectionItem)
        menu.addItem(agentSubmenuItem)
        menu.addItem(loginItemMenuItem)
        menu.addItem(approvalItem)
        menu.addItem(.separator())
        menu.addItem(aboutItem)
        menu.addItem(quitItem)

        refreshMenu()
        updateStatusItem()
    }

    private func disabledItem() -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func refreshMenu() {
        let decision = evaluateDecision()

        statusTitleItem.attributedTitle = NSAttributedString(
            string: decision.menuTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold)
            ]
        )
        statusDetailItem.attributedTitle = NSAttributedString(
            string: decision.menuDetail,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )

        enabledItem.state = enabled ? .on : .off
        nowPlayingOnlyItem.state = nowPlayingOnly ? .on : .off
        agentDetectionItem.state = agentDetectionEnabled ? .on : .off

        let loginOn = loginItem.isOn
        loginItemMenuItem.state = loginOn ? .on : .off
        loginItemMenuItem.title = loginItem.status == .requiresApproval
            ? "开机自动启动（等待批准）"
            : "开机自动启动"
        approvalItem.isHidden = loginItem.status != .requiresApproval

        refreshAgentSubmenu()
        refreshBlockerItems()
        updateStatusItem()
    }

    private func refreshAgentSubmenu() {
        agentSubmenu.removeAllItems()

        let activeCounts = Dictionary(grouping: agentState.activeSessions, by: \.agent)
            .mapValues(\.count)

        for status in hookInstaller.allStatuses() {
            let suffix: String
            if let runningCount = activeCounts[status.agent], runningCount > 0 {
                suffix = runningCount > 1 ? "运行中 · \(runningCount)" : "运行中"
            } else {
                suffix = status.modeDescription
            }

            let item = NSMenuItem(
                title: "\(status.agent.displayName)（\(suffix)）",
                action: #selector(toggleAgentHook(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = status.agent.rawValue
            if !status.agent.supportsHooks {
                item.toolTip = "零配置日志监听：\(status.configPath)"
                item.isEnabled = status.detected || status.sessionLogAvailable
                item.state = status.sessionLogAvailable ? .on : .off
            } else {
                item.toolTip = status.configPath
                item.isEnabled = status.detected || status.hookInstalled
                if status.hookNeedsRepair {
                    item.state = .mixed
                } else if status.hookInstalled {
                    item.state = .on
                } else if status.sessionLogAvailable {
                    item.state = .mixed
                } else {
                    item.state = .off
                }
            }
            agentSubmenu.addItem(item)
        }

        agentSubmenu.addItem(.separator())

        let staleCount = hookInstaller.agentsNeedingHookRepair().count
        if staleCount > 0 {
            let repairItem = NSMenuItem(
                title: "修复失效的 Hook 路径（\(staleCount)）",
                action: #selector(repairStaleAgentHooks(_:)),
                keyEquivalent: ""
            )
            repairItem.target = self
            agentSubmenu.addItem(repairItem)
        }

        let installAllItem = NSMenuItem(
            title: "一键接入已检测到的 Agent",
            action: #selector(installAllDetectedAgents(_:)),
            keyEquivalent: ""
        )
        installAllItem.target = self
        agentSubmenu.addItem(installAllItem)

        let uninstallAllItem = NSMenuItem(
            title: "移除全部 ScreenStay Hook",
            action: #selector(uninstallAllAgents(_:)),
            keyEquivalent: ""
        )
        uninstallAllItem.target = self
        agentSubmenu.addItem(uninstallAllItem)

        agentSubmenu.addItem(.separator())

        let displayPolicyItem = NSMenuItem(
            title: "Agent 运行时保持屏幕常亮",
            action: #selector(setAgentPolicyDisplayAndSystem(_:)),
            keyEquivalent: ""
        )
        displayPolicyItem.target = self
        displayPolicyItem.state = agentPowerPolicy == .displayAndSystem ? .on : .off
        agentSubmenu.addItem(displayPolicyItem)

        let systemOnlyPolicyItem = NSMenuItem(
            title: "Agent 运行时仅防休眠（允许熄屏）",
            action: #selector(setAgentPolicySystemOnly(_:)),
            keyEquivalent: ""
        )
        systemOnlyPolicyItem.target = self
        systemOnlyPolicyItem.state = agentPowerPolicy == .systemOnly ? .on : .off
        agentSubmenu.addItem(systemOnlyPolicyItem)
    }

    /// Rebuilds the "other apps affecting display sleep" section. The list is
    /// refreshed whenever the menu opens or ScreenStay's media state changes.
    private func refreshBlockerItems() {
        for item in blockerItems {
            menu.removeItem(item)
        }
        blockerItems.removeAll()

        guard let blockers = sleepBlockerMonitor.currentBlockers() else {
            blockerHeaderItem.title = "无法读取影响熄屏的应用"
            return
        }

        if blockers.isEmpty {
            blockerHeaderItem.title = "没有其他应用影响熄屏"
            return
        }

        blockerHeaderItem.title = blockers.count == 1
            ? "其他影响熄屏的应用（1）"
            : "其他影响熄屏的应用（\(blockers.count)）"

        let headerIndex = menu.index(of: blockerHeaderItem)
        guard headerIndex >= 0 else { return }

        let maximumVisible = 6
        for (offset, blocker) in blockers.prefix(maximumVisible).enumerated() {
            let item = NSMenuItem(title: blocker.name, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.indentationLevel = 1
            item.toolTip = blocker.detail
            menu.insertItem(item, at: headerIndex + 1 + offset)
            blockerItems.append(item)
        }

        if blockers.count > maximumVisible {
            let remaining = blockers.count - maximumVisible
            let more = NSMenuItem(
                title: "另有 \(remaining) 个应用…",
                action: nil,
                keyEquivalent: ""
            )
            more.isEnabled = false
            more.indentationLevel = 1
            menu.insertItem(more, at: headerIndex + 1 + maximumVisible)
            blockerItems.append(more)
        }
    }

    // MARK: - State

    private func applyState() {
        let decision = evaluateDecision()
        power.apply(mode: decision.desiredMode, reason: decision.assertionReason)
        refreshMenu()
    }

    @objc private func toggleEnabled(_ sender: Any?) {
        enabled.toggle()
        defaults.set(enabled, forKey: Keys.enabled)
        applyState()
    }

    @objc private func toggleNowPlayingOnly(_ sender: Any?) {
        nowPlayingOnly.toggle()
        defaults.set(nowPlayingOnly, forKey: Keys.nowPlayingOnly)
        monitor.nowPlayingOnly = nowPlayingOnly
        applyState()
    }

    @objc private func toggleAgentDetection(_ sender: Any?) {
        agentDetectionEnabled.toggle()
        defaults.set(agentDetectionEnabled, forKey: Keys.agentDetectionEnabled)
        if agentDetectionEnabled {
            agentMonitor.start()
        } else {
            agentMonitor.stop()
            agentState = AgentMonitorState()
        }
        applyState()
    }

    @objc private func toggleAgentHook(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let agent = AgentKind(rawValue: raw) else {
            return
        }

        let status = hookInstaller.status(for: agent)
        if !agent.supportsHooks {
            showDoubaoWorkZeroConfigNoteAlert(logPath: status.configPath)
            return
        }
        do {
            if status.hookInstalled && !status.hookNeedsRepair {
                _ = try hookInstaller.uninstall(agent: agent)
            } else {
                let result = try hookInstaller.install(agent: agent)
                if let snippet = result.yamlSnippet {
                    showDeepSeekSnippetAlert(configPath: result.configPath, snippet: snippet)
                } else if agent == .trae {
                    showTraeHookNoteAlert(configPath: result.configPath)
                }
            }
            refreshMenu()
        } catch {
            showAgentHookError(agent: agent, error: error)
        }
    }

    @objc private func repairStaleAgentHooks(_ sender: Any?) {
        let outcome = hookInstaller.repairStaleHooks()
        refreshMenu()

        if !outcome.errors.isEmpty {
            let details = outcome.errors
                .map { "\($0.0.displayName)：\($0.1.localizedDescription)" }
                .joined(separator: "\n")
            showAlert(
                style: .warning,
                title: "部分 Hook 修复失败",
                message: details
            )
            return
        }

        if !outcome.repaired.isEmpty {
            let names = outcome.repaired.map { $0.agent.displayName }.joined(separator: "、")
            showAlert(
                style: .informational,
                title: "已修复 Agent Hook 路径",
                message: "已将以下 Agent 的 Hook 路径更新为当前位置：\n\(names)"
            )
        }
    }

    @objc private func installAllDetectedAgents(_ sender: Any?) {
        let result = hookInstaller.installAllDetected()
        refreshMenu()

        if !result.errors.isEmpty {
            let details = result.errors
                .map { "\($0.0.displayName)：\($0.1.localizedDescription)" }
                .joined(separator: "\n")
            showAlert(
                style: .warning,
                title: "部分 Agent Hook 接入失败",
                message: details
            )
            return
        }

        if result.installed.isEmpty {
            showAlert(
                style: .informational,
                title: "未检测到支持的 Agent",
                message: "未在本机检测到需要写入 Hook 的 Agent；你仍可直接在子菜单中选择单项配置。"
            )
        } else if let dsh = result.installed.first(where: { $0.agent == .deepseekHarness }),
                  let snippet = dsh.yamlSnippet {
            let names = result.installed.map { $0.agent.displayName }.joined(separator: "、")
            showDeepSeekSnippetAlert(
                configPath: dsh.configPath,
                snippet: snippet,
                summaryPrefix: "已接入：\(names)\n\n"
            )
        } else {
            let names = result.installed.map { $0.agent.displayName }.joined(separator: "、")
            showAlert(
                style: .informational,
                title: "已完成 Agent Hook 接入",
                message: "已写入以下 Agent 配置（原文件均已自动保留 .screenstay.bak 备份）：\n\(names)"
            )
        }
    }

    @objc private func uninstallAllAgents(_ sender: Any?) {
        let result = hookInstaller.uninstallAll()
        refreshMenu()
        if !result.errors.isEmpty {
            let details = result.errors
                .map { "\($0.0.displayName)：\($0.1.localizedDescription)" }
                .joined(separator: "\n")
            showAlert(
                style: .warning,
                title: "部分 Hook 移除失败",
                message: details
            )
        }
    }

    @objc private func setAgentPolicyDisplayAndSystem(_ sender: Any?) {
        updateAgentPowerPolicy(.displayAndSystem)
    }

    @objc private func setAgentPolicySystemOnly(_ sender: Any?) {
        updateAgentPowerPolicy(.systemOnly)
    }

    private func updateAgentPowerPolicy(_ policy: AgentPowerPolicy) {
        guard agentPowerPolicy != policy else { return }
        agentPowerPolicy = policy
        defaults.set(policy.rawValue, forKey: Keys.agentPowerPolicy)
        applyState()
    }

    @objc private func toggleLoginItem(_ sender: Any?) {
        let turnOn = !loginItem.isOn
        do {
            let needsApproval = try loginItem.setEnabled(turnOn)
            refreshMenu()
            if turnOn, needsApproval {
                showApprovalAlert()
            }
        } catch {
            refreshMenu()
            showLoginError(error)
        }
    }

    @objc private func openLoginItemSettings(_ sender: Any?) {
        loginItem.openLoginItemsSettings()
    }

    // MARK: - Alerts and About

    private func showApprovalAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "需要批准开机自启"
        alert.informativeText = """
        macOS 已把 ScreenStay 加入登录项，但还需要你在“系统设置 → 通用 → 登录项”中允许它运行。

        批准后，下次登录时它会自动出现在菜单栏。
        """
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            loginItem.openLoginItemsSettings()
        }
    }

    private func showLoginError(_ error: Error) {
        showAlert(
            style: .warning,
            title: "无法设置开机自启",
            message: """
            \(error.localizedDescription)

            如果仍然失败，请先把 ScreenStay 拖到“应用程序”文件夹，再重新打开开关。
            """
        )
    }

    private func showAgentHookError(agent: AgentKind, error: Error) {
        showAlert(
            style: .warning,
            title: "无法配置 \(agent.displayName) Hook",
            message: error.localizedDescription
        )
    }

    private func showDeepSeekSnippetAlert(
        configPath: String,
        snippet: String,
        summaryPrefix: String = ""
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "DeepSeek Harness Hook 已生成"
        alert.informativeText = """
        \(summaryPrefix)ScreenStay 已默认通过 ~/.dsh/sessions/ 零配置监听 DeepSeek Harness。
        如需更精确的 Hook 事件，已生成独立配置文件：
        \(configPath)

        请将以下片段添加到对应 profile 的 cordis.patch.yml：
        \(snippet)
        """
        alert.addButton(withTitle: "复制 YAML 片段")
        alert.addButton(withTitle: "好")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(snippet, forType: .string)
        }
    }

    private func showTraeHookNoteAlert(configPath: String) {
        showAlert(
            style: .informational,
            title: "Trae Hook 已写入",
            message: """
            ScreenStay 已默认通过 Trae 本地运行日志零配置监听任务状态，无需额外配置即可触发防熄屏。

            已同时将 Hook 配置写入：
            \(configPath)

            如需启用 Trae 原生 Hook 通道以获得更精确的用户等待/立即结束信号，请在 Trae 中打开「设置 → Hooks → 全局」开关（默认关闭）。
            """
        )
    }

    private func showDoubaoWorkZeroConfigNoteAlert(logPath: String) {
        showAlert(
            style: .informational,
            title: "豆包工作零配置检测",
            message: """
            豆包工作已通过本地运行日志零配置检测任务状态，无需修改任何配置文件即可在执行任务时自动防熄屏，任务结束后自动释放。

            监听日志目录：
            \(logPath)
            """
        )
    }

    private func showAlert(style: NSAlert.Style, title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func promptRepairStaleHooks(agents: [AgentKind]) {
        let names = agents.map(\.displayName).joined(separator: "、")
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "检测到 AI Agent Hook 路径已失效"
        alert.informativeText = """
        以下 Agent 已接入的 ScreenStay 路径不再指向当前运行的应用（可能因为移动或更新了 App 位置）：
        \(names)

        是否立即一键更新它们的 Hook 路径？
        """
        alert.addButton(withTitle: "一键修复接入")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            repairStaleAgentHooks(nil)
        }
    }

    @objc private func showAbout(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let version = AppVersion.shortVersion
        let credits = NSAttributedString(
            string: "播放音乐、视频或执行 AI Agent 任务时自动阻止屏幕休眠。\n点击菜单栏图标即可随时开关。",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "ScreenStay",
            .applicationVersion: version,
            .version: AppVersion.buildNumber,
            .credits: credits
        ])
    }

    @objc private func quit(_ sender: Any?) {
        monitor.stop()
        agentMonitor.stop()
        power.release()
        NSApp.terminate(nil)
    }
}
