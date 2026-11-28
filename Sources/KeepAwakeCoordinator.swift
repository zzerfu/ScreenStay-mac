import Foundation

enum StatusDotTone: Equatable {
    case green
    case blue
    case orange
}

struct KeepAwakeDecision: Equatable {
    let desiredMode: PowerHoldMode
    let assertionReason: String
    let menuTitle: String
    let menuDetail: String
    let tooltipText: String
    let dotTone: StatusDotTone?
}

/// Pure arbitration logic combining media playback and AI agent activity into
/// the effective power-assertion mode and menu status presentation.
enum KeepAwakeCoordinator {
    static func evaluate(
        enabled: Bool,
        nowPlayingOnly: Bool,
        isNowPlayingAvailable: Bool,
        mediaState: MediaState,
        agentDetectionEnabled: Bool,
        agentPowerPolicy: AgentPowerPolicy,
        agentState: AgentMonitorState,
        powerMode: PowerHoldMode,
        powerError: String?
    ) -> KeepAwakeDecision {
        let mediaActive = mediaState.isPlaying
        let agentActive = agentDetectionEnabled && agentState.isActive

        let mediaMode: PowerHoldMode = mediaActive ? .displayAndSystem : .none
        let agentMode: PowerHoldMode
        if agentActive {
            agentMode = agentPowerPolicy == .displayAndSystem ? .displayAndSystem : .systemOnly
        } else {
            agentMode = .none
        }

        let desiredMode: PowerHoldMode = enabled ? max(mediaMode, agentMode) : .none
        let reason = makeReason(
            mediaActive: mediaActive,
            mediaSource: mediaState.source,
            agentActive: agentActive,
            agentSummary: agentState.asciiSummaryText
        )

        if !enabled {
            let detail: String
            if mediaActive && agentActive {
                detail = "检测到媒体与 Agent 任务，但开关已关闭"
            } else if mediaActive {
                detail = "检测到媒体播放，但开关已关闭"
            } else if agentActive {
                detail = "检测到 Agent 任务，但开关已关闭"
            } else {
                detail = "不会阻止屏幕休眠"
            }
            return KeepAwakeDecision(
                desiredMode: .none,
                assertionReason: reason,
                menuTitle: "ScreenStay 已关闭",
                menuDetail: detail,
                tooltipText: "ScreenStay：已关闭，不会阻止屏幕休眠（单击开关，右键菜单）",
                dotTone: nil
            )
        }

        if desiredMode == .none {
            let title = agentDetectionEnabled ? "等待媒体或任务" : "等待媒体播放"
            let detail: String
            if nowPlayingOnly {
                if isNowPlayingAvailable {
                    detail = agentDetectionEnabled
                        ? "监听系统播放列表与 AI Agent 任务"
                        : "仅响应系统播放列表中的媒体"
                } else {
                    detail = "系统播放列表不可用，可关闭严格模式"
                }
            } else {
                detail = agentDetectionEnabled
                    ? "播放媒体或执行 Agent 任务时自动保持"
                    : "播放音乐或视频时自动保持亮屏"
            }

            let tooltipStatus: String
            if nowPlayingOnly && !isNowPlayingAvailable && !agentDetectionEnabled {
                tooltipStatus = "系统播放列表不可用"
            } else {
                tooltipStatus = title
            }

            return KeepAwakeDecision(
                desiredMode: .none,
                assertionReason: reason,
                menuTitle: title,
                menuDetail: detail,
                tooltipText: "ScreenStay：\(tooltipStatus)（单击开关，右键菜单）",
                dotTone: nil
            )
        }

        let mediaSource = mediaState.source ?? "媒体"
        let agentSummary = agentState.summaryText ?? "AI Agent"

        let menuTitle: String
        if mediaActive && agentActive {
            menuTitle = "正在运行 · \(shortened(agentSummary, maxLength: 12)) + 媒体"
        } else if agentActive {
            menuTitle = "正在执行 · \(shortened(agentSummary))"
        } else {
            menuTitle = "正在播放 · \(shortened(mediaSource))"
        }

        let menuDetail: String
        let tooltipStatus: String
        let dotTone: StatusDotTone

        switch powerMode {
        case .displayAndSystem:
            menuDetail = (mediaActive && agentActive) ? "媒体与 Agent 运行中，屏幕保持常亮" : "屏幕保持常亮"
            if mediaActive && agentActive {
                tooltipStatus = "媒体播放与 \(agentSummary) 运行中，屏幕保持常亮"
            } else if agentActive {
                tooltipStatus = "正在执行 \(agentSummary)，屏幕保持常亮"
            } else {
                tooltipStatus = "正在播放 \(mediaSource)，屏幕保持常亮"
            }
            dotTone = .green

        case .systemOnly:
            menuDetail = "仅防系统休眠（允许屏幕熄灭）"
            tooltipStatus = "正在执行 \(agentSummary)，仅防系统休眠"
            dotTone = .blue

        case .none:
            if let powerError {
                menuDetail = "无法阻止休眠：\(shortened(powerError, maxLength: 28))"
            } else {
                menuDetail = "正在应用电源策略…"
            }
            tooltipStatus = "检测到活动任务，但无法阻止屏幕休眠"
            dotTone = .orange
        }

        return KeepAwakeDecision(
            desiredMode: desiredMode,
            assertionReason: reason,
            menuTitle: menuTitle,
            menuDetail: menuDetail,
            tooltipText: "ScreenStay：\(tooltipStatus)（单击开关，右键菜单）",
            dotTone: dotTone
        )
    }

    private static func makeReason(
        mediaActive: Bool,
        mediaSource: String?,
        agentActive: Bool,
        agentSummary: String?
    ) -> String {
        if mediaActive && agentActive {
            let agent = agentSummary ?? "agent"
            return "ScreenStay: media & agent (\(agent))"
        }
        if agentActive {
            let agent = agentSummary ?? "agent"
            return "ScreenStay: agent running (\(agent))"
        }
        if mediaActive {
            if let mediaSource, !mediaSource.isEmpty, isPrintableASCII(mediaSource) {
                return "ScreenStay: media is playing (\(mediaSource))"
            }
            return "ScreenStay: media is playing"
        }
        return "ScreenStay: idle"
    }

    private static func isPrintableASCII(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }

    private static func shortened(_ text: String, maxLength: Int = 18) -> String {
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength)) + "…"
    }
}
