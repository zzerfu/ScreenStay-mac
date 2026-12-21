# ScreenStay 更新记录

本文件记录 ScreenStay 从 1.0.0 到当前版本的变更。

[使用说明](README.md) · [下载 1.3.6 DMG](https://github.com/zzerfu/ScreenStay-mac/releases/download/v1.3.6/ScreenStay-1.3.6.dmg) · [下载 1.3.6 ZIP](https://github.com/zzerfu/ScreenStay-mac/releases/download/v1.3.6/ScreenStay-1.3.6.zip)

| 项目 | 内容 |
| --- | --- |
| 当前版本 | **1.3.6**（Build 16） |
| 适用系统 | macOS 13 及以上 |
| 架构 | Apple Silicon（arm64）+ Intel（x86_64） |
| 最新变化 | 新增 Gemini 桌面端本地文件/命令处理零配置监听（共 11 个 Agent），调整菜单排序，精简接入提示 |

> **建议：** 所有旧版本用户直接升级到 1.3.6。升级不会清除总开关、严格模式或登录项设置。

## 目录

- [版本总览](#版本总览)
- [1.3.6](#136---2026-12-21)
- [1.3.5](#135---2026-12-16)
- [1.3.4](#134---2026-12-13)
- [1.3.3](#133---2026-12-06)
- [1.3.2](#132---2026-11-29)
- [1.3.1](#131---2026-11-28)
- [1.3.0](#130---2026-11-28)
- [1.2.3](#123---2026-11-04)
- [1.2.2](#122---2026-11-04)
- [1.2.1](#121---2026-11-04)
- [1.2.0](#120---2026-11-04)
- [1.1.0](#110---2026-11-03)
- [1.0.0](#100---2026-11-03)
- [版本规则](#版本规则)
- [相关链接](#相关链接)

## 版本总览

| 版本 | 日期 | 类型 | 摘要 |
| --- | --- | --- | --- |
| [1.3.6](#136---2026-12-21) | 2026-12-21 | 功能 | 新增 Gemini 桌面端本地文件/命令处理零配置监听（共 11 个 Agent），调整菜单排序，精简接入提示 |
| [1.3.5](#135---2026-12-16) | 2026-12-16 | 功能 | 新增 ZCode 任务检测与 Hook 接入（共 10 个 Agent），构建号自动递增 |
| [1.3.4](#134---2026-12-13) | 2026-12-13 | 功能 | 新增 Qoder / Qoder CN 任务检测与 Hook 接入，关于页面显示 1.3.4 |
| [1.3.3](#133---2026-12-06) | 2026-12-06 | 功能 | 新增豆包工作零配置检测与 Claude 桌面端监听，移除 Gemini CLI |
| [1.3.2](#132---2026-11-29) | 2026-11-29 | 修复 | 支持 Trae CN 探测、`~/.trae-cn/hooks.json` 与 `version: 1` 嵌套 Hook 格式 |
| [1.3.1](#131---2026-11-28) | 2026-11-28 | 修复 | 修复会话键迁移/停止匹配、长思考续期、非数组配置保护与 `pmset` ASCII 断言名 |
| [1.3.0](#130---2026-11-28) | 2026-11-28 | 功能 | 新增 8 大 AI Agent 任务检测、Hook 一键管理、仅防休眠策略 |
| [1.2.3](#123---2026-11-04) | 2026-11-04 | 修复 | 改用系统 Perl 读取真实播放状态，修复暂停后仍显示播放 |
| [1.2.2](#122---2026-11-04) | 2026-11-04 | 修复 | 改用 JXA 读取真实 Now Playing 播放速率，修复严格模式不触发、绿点不出现 |
| [1.2.1](#121---2026-11-04) | 2026-11-04 | 过渡修复 | 改用 MRNowPlayingRequest，部分系统上状态仍为 Paused |
| [1.2.0](#120---2026-11-04) | 2026-11-04 | 功能 | 新增“仅系统媒体播放时触发”严格模式开关 |
| [1.1.0](#110---2026-11-03) | 2026-11-03 | 功能 | 右键菜单显示其他影响熄屏的应用 |
| [1.0.0](#100---2026-11-03) | 2026-11-03 | 首发 | 菜单栏开关、媒体播放检测、防熄屏、开机自启 |

---

## 1.3.6 - 2026-12-21

**版本号：** `CFBundleShortVersionString = 1.3.6`，`CFBundleVersion = 16`

### 新增

- **Gemini 桌面端本地任务零配置监听**：通过 FSEvents + vnode 监控 `~/Library/Caches/com.google.GeminiMacOS/Logs/diagnostic*.log`（忽略 `launcher*.log`），绑定 `com.google.GeminiMacOS` 进程 PID，仅在本地文件/命令工具调用时触发防熄屏，纯云端对话不会触发或误报。
- **诊断与自检覆盖**：`--selftest-agents` 增加 Gemini 零配置检测/无副作用校验、11 项菜单顺序校验、日志解析单测（云端事件忽略与本地工具事件触发）、协调器 ASCII 原因校验及实时 FSEvents 触发/释放测试。

### 变更

- **菜单排序调整**：按「海外产品在上 → 国内产品其次 → 纯汉字在最底部」排列，新增 `Gemini` 并紧跟在 `Antigravity` 下方。
- **精简 Agent 接入提示**：一键接入与单项接入提示仅展示已接入哪些 Agent，不再弹出配置文件路径、`.screenstay.bak` 备份、YAML 片段或写入方式说明；同时泛化零配置 Agent 状态与 tooltip 文案。
- **Agent 数量更新**：README 与自检文案同步为 11 个主流 Agent。

---

## 1.3.5 - 2026-12-16

**版本号：** `CFBundleShortVersionString = 1.3.5`，`CFBundleVersion = 14`

### 新增

- **ZCode 任务检测与 Hook 接入**：支持写入或移除 `~/.zcode/cli/config.json` 中的 `hooks`（`UserPromptSubmit`、`PostToolUse`、`PostToolUseFailure`、`PermissionRequest`、`Stop`），自动保留用户已有的 `mcp` 等配置；ZCode Hook 不输出 stdout，并兼容 `PostToolUseFailure` 事件。
- **诊断与自检覆盖**：`--selftest-agents` 增加 ZCode Hook 安装 / 卸载、`hooks.enabled` 置位、`hooks.events` 结构异常保护、空 stdout 与 fail-open 延迟等测试。

### 变更

- **构建号自动递增**：`build.sh` 每次构建都会将 `CFBundleVersion` 加 1 并写入校验，设置 `SCREENSTAY_SKIP_BUILD_BUMP=1` 可跳过；构建号不再手动重置或复用。
- **版本信息显示 Build 号**：`--version` 与关于面板同步显示 Build 号，本版为 `1.3.5`（Build 14）。
- **应用图标更新**：应用图标改为白色背景。
- **Agent 数量更新**：README 与诊断文案同步为 10 个主流 Agent。
- **工程协作文档**：新增 `AGENTS.md` / `CLAUDE.md` 构建号约定，`.gitignore` 补充忽略打包产物与本地工具状态。

---

## 1.3.4 - 2026-12-13

**版本号：** `CFBundleShortVersionString = 1.3.4`，`CFBundleVersion = 11`

### 新增

- **Qoder / Qoder CN 任务检测**：国际版与国内版均支持零配置监听 `~/.qoder/projects/`、`~/.qoder-cn/projects/` 会话记录，识别任务开始、工具调用、心跳与结束状态。
- **Qoder Hook 接入**：支持写入或移除 `~/.qoder/settings.json`、`~/.qoder-cn/settings.json`，自动保留用户已有 Hook 与插件配置，并兼容 `queryend` 事件。
- **诊断与自检覆盖**：`--diagnose`、`--selftest-agents` 增加 Qoder 检测、Hook 安装/卸载、会话状态分类与实时监听释放测试。

### 变更

- **关于页面版本同步**：关于面板与 `--version` 统一从 App Bundle 读取版本号，本版显示 `1.3.4`。
- **应用图标刷新**：更新菜单栏与安装包使用的应用图标资源。
- **Agent 数量更新**：README 与诊断文案同步为 9 个主流 Agent。

---

## 1.3.3 - 2026-12-06

**版本号：** `CFBundleShortVersionString = 1.3.3`，`CFBundleVersion = 10`

### 新增

- **豆包工作（DoubaoWork）零配置检测**：无需 Hook，直接监听 `~/Library/Application Support/DoubaoWork/sdk_storage/log/saman_frontend_*.log`，解析会话开始、心跳与结束事件；支持日志尾随、滚动切文件与目录 vnode 事件（最多 4 个活跃句柄）。
- **Claude 桌面端会话监听**：补充监听 `~/Library/Application Support/Claude*/local-agent-mode-sessions` 与 `claude-code-sessions`，解析 `audit.jsonl`，兼容官方 Claude 与 `Claude-3p` 目录。
- **诊断增强**：`--diagnose` 新增 Claude 桌面端审计日志、豆包工作日志解析与 Hook 安装/卸载空操作安全检查等条目，便于排查“未检测到任务”。

### 变更

- **移除 Gemini CLI 支持**：Agent 列表保持 8 项，Antigravity 继续使用 `~/.gemini/config/hooks.json`。
- **菜单区分接入方式**：无 Hook 能力的 Agent 显示为「零配置日志监听」，按日志可用性点亮，不再展示 Hook 状态。
- **命名调整**：`Claude Code` 显示为 `Claude / Claude Code`；电源断言原因改用 ASCII 显示名，避免 `pmset` 中出现中文断言名。

### 修复

- **迟到事件不再复活已结束任务**：任务停止后到达的上传/错误日志按时间窗口抑制，避免屏幕被反复点亮。
- **启动不做历史回放**：日志监听首次挂载时按文件偏移与首行种子跳过历史内容，只处理新写入的会话。
- **审计日志容错**：容忍 `audit.jsonl` 尾部不完整行与附加元数据，避免解析中断导致状态丢失。

---

## 1.3.2 - 2026-11-29

**版本号：** `CFBundleShortVersionString = 1.3.2`，`CFBundleVersion = 9`

### 修复

- **支持 Trae CN 检测与双版本并存**：新增检测 `~/.trae-cn`、`~/Library/Application Support/Trae CN`、`Trae CN.app` / `TRAE CN.app` / `TraeCN.app` 及 `trae-cn` CLI；命令行 `--hook` / `--install-agent-hooks` / `--uninstall-agent-hooks` 同步支持 `trae-cn` 别名。
- **适配 Trae CN 全局 Hook 路径**：Trae CN 探测命中后自动写入/移除 `~/.trae-cn/hooks.json`；国际版与国内版同时存在时自动同步处理两者。
- **对齐 Trae 官方 Hook 规范**：默认写入 `"version": 1` 与嵌套 `hooks` 分组结构（`PostToolUse`、`Notification` 带 `"matcher": "*"`），并继续向后兼容已有的旧版扁平配置。

---

## 1.3.1 - 2026-11-28

**版本号：** `CFBundleShortVersionString = 1.3.1`，`CFBundleVersion = 8`

### 修复

- **Hook 会话键兜底匹配与迁移**：当 `Start` 因 stdin 读取超时退化为 `pid-xxx` / `default`，而后续 `Heartbeat` 或 `Stop` 携带真实 `session_id` 时，按 `agent + ownerPID` 精准迁移或匹配释放（反之亦然），同时保持同 PID 多标签隔离。
- **长思考任务续期与双通道协同**：默认 Hook 租约 TTL 从 `300s` 提升至 `1200s`（20 分钟），`--hook` stdin 读取首轮超时放宽至 `150ms`；移除 30 分钟全局日志屏蔽，改为活跃 Hook 期间由会话日志心跳直接为原 Hook 租约续期，并配合 `15s` 停止后冷却防止延迟日志复活会话。
- **非数组 Hook 配置结构保护**：安装 Hook 前校验 `hooks` 与目标事件值结构，遇到对象形式或非预期类型直接报错跳过而不静默替换；混合非字典数组条目在安装/卸载时均原样保留。
- **修复 `pmset -g assertions` 空断言名称**：确保传给 `IOPMAssertion` 的 `reason` 严格为可打印 ASCII（多任务与媒体来源回退 ASCII 摘要），避免包含中文时被 `pmset` 渲染成 `named: ""`。

---

## 1.3.0 - 2026-11-28

**版本号：** `CFBundleShortVersionString = 1.3.0`，`CFBundleVersion = 7`

### 新增

- **AI Agent 任务检测**：支持 Claude Code、Codex / ChatGPT、Gemini CLI、Antigravity、Cursor、DeepSeek Harness、WorkBuddy、Trae。
- **双通道识别与安全隔离**：
  - 主力通过极速非阻塞 `--hook` 上报（Unix Domain Datagram），不启动 AppKit，不阻塞 Agent，也不申请敏感系统权限；
  - 补充通过 `FSEvents` 监听本地会话目录尾部状态位（默认零配置支持 DeepSeek Harness 等）。
- **三重防卡死释放保护**：支持多任务并发引用计数、父链 PID 存活探查（进程被强杀立即释放）、等待用户确认宽限及硬 TTL 超时自动归还。
- **AI Agent 接入管理菜单**：支持查看本机 Agent 状态、一键写入/移除 Hook（自动留 `.screenstay.bak` 备份）以及切换“保持亮屏 / 仅防休眠（允许熄屏）”策略（仅防休眠时菜单栏显示蓝点）。
- **新增 CLI 命令**：`--agents`、`--install-agent-hooks`、`--uninstall-agent-hooks`、`--selftest-agents` 与 `--hook <agent> <event>`；`--diagnose` 同步输出 Agent 与电源模式。

---

## 1.2.3 - 2026-11-04

**版本号：** `CFBundleShortVersionString = 1.2.3`，`CFBundleVersion = 6`

### 修复

- 修复音乐暂停后，菜单栏仍显示为播放中、绿点不消失、电源断言继续持有的问题。
- 修复部分播放器暂停后 `kMRMediaRemoteNowPlayingInfoPlaybackRate` 仍停留在 `1` 的误判。

### 变更

- 新增内置 Perl 辅助器：
  - `nowplaying-probe.pl`
  - `libScreenStayNowPlaying.dylib`
  - 通过 `/usr/bin/perl` 调用 `MRMediaRemoteGetNowPlayingApplicationIsPlaying`，获得系统真实的播放/暂停状态。
- 严格模式改为以 Perl 读取的 `playing` 为最终判定；JXA 只负责读取应用名、标题、PID 和 Bundle ID。
- Perl 不可用时，回退到 `PlaybackRate + kAudioProcessPropertyIsRunningOutput + isCurrentlyPlaying` 组合判断。
- JXA 辅助脚本额外返回 `pid`、`bundleIdentifier`、`metadata.isCurrentlyPlaying`。
- 严格模式暂停释放延迟从 5 秒缩短为约 1–3 秒；Core Audio 兼容模式仍保持 5 秒防抖。
- `--nowplaying` 增加 `perlAvailable`、`perlIsPlaying`、`pid`、`bundle`、`metadataPlaying`、`processAudio` 输出。

### 验证

暂停状态下：

```text
perlAvailable=true
perlIsPlaying=false
source=jxa
isPlaying=false
playbackRate=0.0
app=网易云音乐
pid=29508
bundle=com.netease.163music
metadataPlaying=false
```

注意：某些播放器暂停后 `processAudio` 仍可能短暂为 true，但最终判定以 `perlIsPlaying` 为准。

播放状态下 `perlIsPlaying=true`，ScreenStay 正常创建电源断言和绿点；暂停后 1–3 秒内断言释放，绿点消失。

### 已知限制

- 极少数情况下系统 Perl 不可用，会回退到组合判断，暂停释放可能稍晚。
- 静音视频如果既没有进程音频输出、也没有 `isCurrentlyPlaying` 标记，仍可能识别不到。

---

## 1.2.2 - 2026-11-04

**版本号：** `CFBundleShortVersionString = 1.2.2`，`CFBundleVersion = 5`

### 修复

- 修复严格模式下“仅系统媒体播放时触发”无法识别实际播放状态的问题。
- 修复播放媒体时菜单栏图标右侧不出现绿点的问题。
- 修复 macOS 15.4 及以上系统中，旧的 MediaRemote 接口始终返回 `Paused`，导致电源断言不创建的问题。

### 变更

- 严格模式改用 `/usr/bin/osascript` 执行只读 JXA 辅助脚本，读取：
  - `MRNowPlayingRequest.localNowPlayingItem.nowPlayingInfo`
  - `kMRMediaRemoteNowPlayingInfoPlaybackRate`
- 以 `PlaybackRate > 0` 判断正在播放，不再依赖被系统拦截的 `localIsPlaying` / `localPlaybackState`。
- `--nowplaying` 诊断命令增加 `source=jxa`、`isPlaying`、`playbackRate`、`title` 输出。

### 验证

QQ 音乐实际播放时，诊断结果：

```text
source=jxa
isPlaying=true
playbackRate=1.0
app=QQ音乐
title=可能否 (新版)
```

同时成功创建：

```text
PreventUserIdleDisplaySleep named: "ScreenStay: media is playing"
PreventUserIdleSystemSleep named: "ScreenStay: media is playing"
```

菜单栏绿点已实机确认出现。

### 文档

- 新增本更新记录 `CHANGELOG.md`，覆盖 1.0.0 至 1.2.2。

### 已知限制

- 严格模式依赖系统 Now Playing 播放列表；没有登记到播放列表的播放器不会触发。
- 可通过关闭“仅系统媒体播放时触发”回退到 Core Audio 兼容模式。

---

## 1.2.1 - 2026-11-04

**版本号：** `CFBundleShortVersionString = 1.2.1`，`CFBundleVersion = 4`

### 尝试修复

- 旧 C 接口 `MRMediaRemoteGetNowPlayingApplicationIsPlaying` 在 macOS 15.4+ 被系统限制后，改用 Objective-C 桥接 `MRNowPlayingRequest`。
- 新增 `--nowplaying` 命令，用于查看当前播放应用、播放状态和 Bundle ID。
- 保留旧 C 接口作为兼容回退。

### 结果

- 能正确读取当前播放应用名称（例如 `QQ音乐`）。
- 但在 macOS 27 上，`MRNowPlayingRequest.localIsPlaying` 与 `localPlaybackState` 仍返回过期的 `Paused`。
- 该版本作为过渡版本保留记录，实际使用请升级到 **1.2.2**。

---

## 1.2.0 - 2026-11-04

**版本号：** `CFBundleShortVersionString = 1.2.0`，`CFBundleVersion = 3`

### 新增

- 右键菜单新增开关：**“仅系统媒体播放时触发”**，默认开启。
- 严格模式：
  - 只监听 macOS 右上角播放列表（Now Playing）。
  - 不再采样 Core Audio，普通提示音、点击音效、后台音频不会触发。
  - 播放开始后保持亮屏，暂停后约 5 秒释放。
- 关闭严格模式后，回退到 `Core Audio + Now Playing` 兼容模式，用于没有登记 Now Playing 的播放器。
- 开关状态持久化到 `UserDefaults`。

### 变更

- 菜单增加严格模式勾选状态。
- 菜单状态文案区分“仅响应系统播放列表”和“等待音乐或视频播放”。
- 诊断输出增加触发模式：`Now Playing only (strict)` 或 `audio + Now Playing`。

### 已知问题

- 受 macOS 15.4+ MediaRemote 权限限制，严格模式实际无法识别播放，绿点不出现；已在 **1.2.2** 修复。

---

## 1.1.0 - 2026-11-03

**版本号：** `CFBundleShortVersionString = 1.1.0`，`CFBundleVersion = 2`

### 新增

- 右键菜单新增 **“其他影响熄屏的应用”** 区域。
- 通过 `IOPMCopyAssertionsByProcess` 读取当前持有以下断言的进程：
  - `NoDisplaySleepAssertion`
  - `PreventUserIdleDisplaySleep`
- 自动排除 ScreenStay 自己。
- 显示应用名称，多个进程按应用合并。
- 鼠标悬停显示 PID 和断言类型。
- 最多平铺显示 6 个应用，更多显示“另有 N 个应用…”。
- 新增诊断命令：`--blockers`。

### 变更

- 打开右键菜单或媒体状态变化时刷新阻止熄屏应用列表。
- README 增加“查看谁在阻止熄屏”章节。

---

## 1.0.0 - 2026-11-03

**版本号：** `CFBundleShortVersionString = 1.0.0`，`CFBundleVersion = 1`

### 首次发布

- 原生 macOS 菜单栏应用，无 Dock 图标。
- 菜单栏图标：
  - 单击直接开启/关闭保护。
  - 右键（或 Control+单击）打开设置菜单。
  - 关闭时图标变暗，媒体播放时右侧显示绿点。
- 媒体检测：
  - Core Audio 输出设备活动。
  - 系统 Now Playing 状态。
  - 音频信号持续约 2.5 秒才触发，避免提示音误判。
  - 媒体停止后延迟约 5 秒释放。
- 防熄屏：
  - `PreventUserIdleDisplaySleep`
  - `PreventUserIdleSystemSleep`
- “保持屏幕常亮”总开关，关闭后立即释放电源断言。
- 开机自启：
  - 使用 `SMAppService.mainApp` 注册/注销登录项。
  - 支持 macOS 要求批准时的系统设置引导。
- 其他：
  - 菜单显示当前播放应用。
  - 关于面板与退出。
  - 无辅助功能、屏幕录制、麦克风权限。
  - 不联网、不上传数据。
  - 通用二进制、自定义图标、ad-hoc 签名。
  - 提供 DMG、ZIP 与一键安装脚本 `install.command`。

---

## 升级建议

- 从任意旧版本升级：请使用 **1.3.6**。
- 如果之前注册过开机自启，移动 App 到 `/Applications` 后，建议在右键菜单中关闭再重新打开一次“开机自动启动”。
- 升级不会清除已有偏好设置（总开关、严格模式、登录项状态）。

## 版本规则

版本号遵循 `主版本.次版本.修订号`：

- **次版本**（1.3.0）：新增功能或行为变化。
- **修订号**（1.3.6）：新增接入方式或修复、兼容性改进，不改变主要交互。
- `CFBundleVersion` 每次构建递增，当前为 `16`。

## 相关链接

- [使用说明 Markdown](README.md)
- [下载最新 DMG](https://github.com/zzerfu/ScreenStay-mac/releases/download/v1.3.6/ScreenStay-1.3.6.dmg)
- [下载最新 ZIP](https://github.com/zzerfu/ScreenStay-mac/releases/download/v1.3.6/ScreenStay-1.3.6.zip)
