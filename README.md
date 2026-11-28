# ScreenStay

> 一个常驻 macOS 菜单栏的小工具：音乐、视频播放或 AI Agent 执行任务时自动阻止屏幕休眠，结束后自动释放。

[产品页](index.html) · [网页版使用说明](readme.html) · [网页版更新记录](changelog.html) · [下载 DMG](dist/ScreenStay-1.3.0.dmg)

| 项目 | 内容 |
| --- | --- |
| 当前版本 | 1.3.0（Build 7） |
| 系统要求 | macOS 13 及以上 |
| 架构 | Apple Silicon + Intel 通用二进制 |
| 权限 | 无需辅助功能、屏幕录制、麦克风 |
| 网络 | 不联网，不上传数据 |
| 开源 | 源码与构建脚本均在本目录 |

## 目录

- [概览](#概览)
- [功能](#功能)
- [安装](#安装)
- [使用](#使用)
- [检测原理](#检测原理)
- [AI Agent 任务检测](#ai-agent-任务检测)
- [诊断](#诊断)
- [隐私与权限](#隐私与权限)
- [从源码构建](#从源码构建)
- [项目结构](#项目结构)
- [分发与公证](#分发与公证)
- [卸载](#卸载)
- [相关链接](#相关链接)

## 概览

ScreenStay 默认使用**严格模式**：媒体方面只认可 macOS 右上角“正在播放”列表；AI Agent 方面通过生命周期 Hook 与本地会话状态双通道识别任务执行。播放或任务开始后自动创建防熄屏断言；暂停、结束或退出后立即交还系统。

它不模拟鼠标键盘，不修改系统节能设置，也不需要辅助功能或屏幕录制权限。

## 功能

- **只响应系统播放列表**：普通提示音、点击音效和后台声音不会触发。
- **暂停即释放**：读取真实的 Now Playing 播放状态，暂停后约 1–3 秒释放。
- **AI Agent 任务防熄屏**：支持 **Claude Code、Codex / ChatGPT、Gemini CLI、Antigravity、Cursor、DeepSeek Harness、WorkBuddy、Trae**，任务开始自动保持常亮（或可选仅防系统休眠），完成后自动交还系统。
- **菜单栏开关**：单击图标开启/关闭；右键打开设置菜单。
- **影响熄屏的应用**：列出其他持有显示休眠断言的进程，便于排查。
- **开机自启**：通过 `SMAppService` 注册登录项。
- **电源断言**：按需创建 `PreventUserIdleDisplaySleep` 与 `PreventUserIdleSystemSleep`。
- **通用二进制**：同时支持 Apple Silicon 与 Intel。

严格模式关闭后，会回退到 `Core Audio + Now Playing` 兼容模式；任何持续约 2.5 秒以上的音频输出都可能触发。

## 安装

### 下载 DMG（推荐）

1. 双击 `dist/ScreenStay-1.3.0.dmg`。
2. 把 **ScreenStay** 拖入“应用程序”文件夹。
3. 打开 App，菜单栏会出现显示器图标。

也可以使用 ZIP：

- `dist/ScreenStay-1.3.0.zip`
- 或双击 `install.command`，脚本会安装到 `/Applications` 并打开。

> 首次打开如果被 Gatekeeper 拦截，请在「系统设置 → 隐私与安全性」中选择“仍要打开”，或执行：
>
> ```bash
> xattr -dr com.apple.quarantine /Applications/ScreenStay.app
> ```

## 使用

| 操作 | 效果 |
| --- | --- |
| 单击菜单栏图标 | 立即开启或关闭防熄屏 |
| 右键 / Control + 单击 | 打开设置菜单 |
| 菜单 → 保持屏幕常亮 | 总开关，与单击图标等价 |
| 菜单 → 仅系统媒体播放时触发 | 严格模式，默认开启 |
| 菜单 → 检测 AI Agent 任务 | 开启/关闭 Agent 任务检测 |
| 菜单 → AI Agent 接入管理 | 一键接入/移除 Hook，或切换仅防休眠策略 |
| 菜单 → 开机自启 | 注册或取消登录项 |

菜单结构示例：

```text
正在执行 · Claude Code
屏幕保持常亮
其他影响熄屏的应用（1）
  WorkBuddy
────────────
✓ 保持屏幕常亮
✓ 仅系统媒体播放时触发
✓ 检测 AI Agent 任务
  AI Agent 接入管理 ▸
  开机自动启动
  关于 ScreenStay
  退出 ScreenStay
```

- 图标右侧出现**绿点**：媒体播放或 Agent 执行中，且屏幕保持常亮。
- 图标右侧出现**蓝点**：Agent 执行中，且已切换为“仅防休眠（允许熄屏）”。
- 图标变暗：总开关已关闭。
- 媒体暂停、Agent 任务结束或退出 App：电源断言释放。

### 查看谁在阻止熄屏

右键菜单会列出持有 `NoDisplaySleepAssertion` 或 `PreventUserIdleDisplaySleep` 的其他应用。

如果列表为空，说明没有其他应用在阻止熄屏。若屏幕不按设定时间熄灭，可以先看这里。macOS 会汇总所有应用的电源断言，ScreenStay 无法取消其他应用的请求。

> ScreenStay 只阻止空闲熄屏和系统休眠。手动锁屏、合盖、低电量等情况仍按 macOS 自身策略执行。

## 检测原理

严格模式使用两层只读查询：

1. **系统 Perl 辅助器**
   - 通过 `/usr/bin/perl` 加载内置的极小 dylib。
   - 调用 `MRMediaRemoteGetNowPlayingApplicationIsPlaying`，读取真实的播放/暂停状态。
2. **JXA 辅助脚本**
   - 使用 `MRNowPlayingRequest` 读取应用名、标题、PID 和 Bundle ID，用于菜单展示。

如果 Perl 不可用，则回退到：

- `PlaybackRate`
- 播放器进程的 `kAudioProcessPropertyIsRunningOutput`
- 播放器元数据中的 `isCurrentlyPlaying`

确认播放后，App 创建两个 IOPM 电源断言：

- `PreventUserIdleDisplaySleep`
- `PreventUserIdleSystemSleep`

```bash
pmset -g assertions | grep ScreenStay
```

> macOS 15.4 之后，普通第三方 App 直接调用 MediaRemote C 接口或 `MRNowPlayingRequest` 类属性会返回过期的 `Paused`。ScreenStay 使用系统 Perl 作为受信任的读取进程，不申请辅助功能、屏幕录制或麦克风权限。

### 已知限制

- 如果播放器没有向系统登记 Now Playing，严格模式不会触发；可以关闭“仅系统媒体播放时触发”，回退到音频检测。
- 极少数情况下系统 Perl 不可用，会回退到组合判断，暂停释放可能稍晚。
- 完全静音且没有登记 Now Playing 的视频，仍可能识别不到。
- 移动 App 位置后，已注册的开机自启可能指向旧路径；关闭再打开一次“开机自启”即可。

## AI Agent 任务检测

ScreenStay 支持以**零侵入、零敏感权限**方式检测以下 8 个主流 AI Agent：

| Agent | 接入方式（主力） | 补充会话目录监听 |
| --- | --- | --- |
| Claude Code | `~/.claude/settings.json` Hook | `~/.claude/projects/` |
| Codex / ChatGPT | `~/.codex/hooks.json` Hook | `~/.codex/sessions/` |
| Gemini CLI | `~/.gemini/settings.json` Hook | `~/.gemini/tmp/` |
| Antigravity | `~/.gemini/config/hooks.json` Hook | `~/.gemini/antigravity*/brain/` |
| Cursor | `~/.cursor/hooks.json` Hook | — |
| DeepSeek Harness | `~/.dsh/screenstay-hooks.json`（可选挂载 Cordis） | `~/.dsh/sessions/`（默认零配置） |
| WorkBuddy | `~/.workbuddy/settings.json` Hook | — |
| Trae | `~/.trae/hooks.json` Hook | — |

### 机制与可靠性保护

- **非阻塞 Hook 上报**：`ScreenStay --hook <agent> <event>` 在启动 `NSApplication` 之前以纯 POSIX 执行，通过非阻塞 Unix Domain Datagram 发送轻量事件包并立即返回，ScreenStay 未启动时也直接放行，绝不阻塞或卡死 Agent。
- **严格不干预权限**：不挂载 `PreToolUse`，永不输出放行工具权限的字段。
- **三重防卡死释放保护**：
  1. 正常完成（`Stop` / `AfterAgent` / `SessionEnd`）防抖后立即释放；
  2. 通过父链解析绑定 Agent PID，进程被 `Ctrl+C` 或强杀时定时探活自动回收；
  3. 触发等待人工确认（`Notification` / `PermissionRequest`）后缩短为 2 分钟宽限，运行期设 5 分钟硬 TTL 兜底（子进程仍在运行时自动续期）。
- **无损配置写入**：菜单「AI Agent 接入管理」首次写入配置文件前自动生成 `.screenstay.bak` 备份，只增删 ScreenStay 自身条目，不影响用户原有 Hook 与其他配置。

## 诊断

```bash
# 观察 10 秒检测状态（媒体 + Agent）与电源断言
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --diagnose 10

# 查看 8 个 Agent 的接入与日志监听状态
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --agents

# 一键接入 / 移除已检测到 Agent 的 Hook（不传 --home 默认操作当前用户目录）
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --install-agent-hooks
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --uninstall-agent-hooks

# 运行隔离的 Agent 检测自测（全部在 /tmp 中运行，不修改用户目录）
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --selftest-agents

# 查看当前影响熄屏的其他应用
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --blockers

# 查看当前 Now Playing 状态
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --nowplaying

# 查看 / 开启 / 关闭登录项
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --login-status
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --enable-login
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --disable-login
```

播放音乐时，`--nowplaying` 应显示：

```text
perlAvailable=true
perlIsPlaying=true
source=jxa
isPlaying=true
playbackRate=1.0
app=网易云音乐
title=歌曲名
```

`perlIsPlaying` 是最终判定；JXA 部分用于读取应用名和元数据。

## 隐私与权限

- 不联网、不上传播放记录、对话内容或设备信息。
- 不需要辅助功能、屏幕录制或麦克风权限。
- 只读访问 macOS 播放状态、进程音频状态与本机进程存活状态。
- Hook 与会话日志监听仅读取最小结构字段（事件名、会话 ID、状态位），不读取或留存提示词与回复正文。
- 影响熄屏应用列表只在本机读取电源断言。
- 偏好设置保存在本机 `UserDefaults` 中。

## 从源码构建

要求：macOS 13+、Command Line Tools（`swiftc`、`clang`、`codesign`、`iconutil`）。

```bash
cd ScreenStay
./build.sh
open ScreenStay.app
```

构建脚本会：

- 分别编译 `arm64` 与 `x86_64`，并用 `lipo` 合并。
- 编译内置 Perl 辅助器与 Objective-C 桥接。
- 生成 `ScreenStay.app`，在 `/tmp` 完成 ad-hoc 签名。
- 校验签名与 `Info.plist`。

重新生成图标（可选，需要 Pillow）：

```bash
python3 scripts/make_icon.py
```

重新生成 ZIP / DMG：

```bash
./package.sh
```

## 项目结构

```text
ScreenStay/
├── index.html                     # 草地 footer 产品页
├── readme.html                    # 网页版使用说明
├── changelog.html                 # 网页版更新记录
├── docs.css                       # 文档页共享样式
├── README.md
├── CHANGELOG.md
├── build.sh
├── package.sh
├── install.command
├── ScreenStay.app
├── Sources/
│   ├── main.swift
│   ├── AppDelegate.swift
│   ├── KeepAwakeCoordinator.swift
│   ├── AgentTypes.swift
│   ├── AgentMonitor.swift
│   ├── AgentHookCLI.swift
│   ├── AgentSessionWatcher.swift
│   ├── AgentHookInstaller.swift
│   ├── MediaMonitor.swift
│   ├── AudioActivityDetector.swift
│   ├── AudioProcessActivityDetector.swift
│   ├── NowPlayingDetector.swift
│   ├── JXANowPlayingReader.swift
│   ├── PerlNowPlayingProbe.swift
│   ├── PerlNowPlayingProbe.m
│   ├── NowPlayingBridge.h
│   ├── NowPlayingBridge.m
│   ├── PowerController.swift
│   ├── LoginItemManager.swift
│   ├── SleepBlockerMonitor.swift
│   ├── Diagnostics.swift
│   └── nowplaying-probe.pl
├── Resources/
│   ├── Info.plist
│   ├── AppIcon.icns
│   ├── AppIcon-1024.png
│   ├── Profile.jpg
│   └── footer-preview.webp
└── scripts/make_icon.py
```

## 分发与公证

自己使用不需要额外准备。当前 DMG 使用 ad-hoc 签名。

如果要发给别人，需要：

1. Apple Developer Program 账号。
2. Developer ID Application 证书。
3. 使用 hardened runtime 签名 App，再用 `notarytool` 公证。
4. 对 DMG 签名并公证，最后用 `stapler` 装订票据。

否则 Gatekeeper 会提示“无法验证开发者”，对方需要右键打开或手动移除 quarantine。

```bash
codesign --force --deep --options runtime --timestamp \
  --sign "Developer ID Application: Your Name (TEAMID)" ScreenStay.app

ditto -c -k --keepParent ScreenStay.app /tmp/ScreenStay.zip
xcrun notarytool submit /tmp/ScreenStay.zip --keychain-profile "AC_PASSWORD" --wait
xcrun stapler staple ScreenStay.app
```

> 本 App 使用 MediaRemote 读取 Now Playing 信息，不适合提交 Mac App Store；通过 Developer ID 在 App Store 之外分发没有问题。

## 卸载

1. 右键菜单栏图标，取消“开机自启”。
2. 选择“退出 ScreenStay”。
3. 删除 `/Applications/ScreenStay.app`。
4. 可选：清理偏好设置。

```bash
defaults delete com.zzerfu.ScreenStay
```

## 相关链接

- [产品页](index.html)
- [网页版使用说明](readme.html)
- [网页版更新记录](changelog.html)
- [更新记录 Markdown](CHANGELOG.md)
- [下载 1.3.0 DMG](dist/ScreenStay-1.3.0.dmg)
