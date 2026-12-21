<div align="center">
  <img src="Resources/AppIcon-1024.png" width="96" height="96" alt="ScreenStay" />
  <h1>ScreenStay</h1>
  <p><strong>播放与任务时保持清醒，结束后安静休眠。</strong></p>
  <p>常驻 macOS 菜单栏的轻量防熄屏工具：音乐、视频播放或 AI Agent 执行任务时自动阻止屏幕休眠，结束后立即交还系统。</p>
  <p>
    <a href="https://github.com/zzerfu/ScreenStay-mac/releases/latest"><img src="https://img.shields.io/github/v/release/zzerfu/ScreenStay-mac?label=Release&color=386b56&style=flat" alt="Release" /></a>
    <img src="https://img.shields.io/badge/macOS-13.0%2B-475569?style=flat&logo=apple&logoColor=white" alt="macOS 13.0+" />
    <img src="https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-475569?style=flat" alt="Apple Silicon & Intel" />
    <img src="https://img.shields.io/badge/Permissions-Zero%20Required-386b56?style=flat" alt="Zero Permissions Required" />
    <img src="https://img.shields.io/badge/Network-Offline-475569?style=flat" alt="Offline" />
  </p>
  <p>
    <a href="https://github.com/zzerfu/ScreenStay-mac/releases/download/v1.3.6/ScreenStay-1.3.6.dmg"><strong>下载 DMG（1.3.6）</strong></a>
    &nbsp;·&nbsp;
    <a href="https://github.com/zzerfu/ScreenStay-mac/releases/download/v1.3.6/ScreenStay-1.3.6.zip">下载 ZIP</a>
    &nbsp;·&nbsp;
    <a href="https://tools.zzerfu.cn/ScreenStay/">产品官网</a>
    &nbsp;·&nbsp;
    <a href="CHANGELOG.md">更新记录</a>
    &nbsp;·&nbsp;
    <a href="https://github.com/zzerfu/ScreenStay-win">Windows 版</a>
  </p>
  <p>
    <a href="#核心特性">核心特性</a>
    &nbsp;·&nbsp;
    <a href="#安装">安装</a>
    &nbsp;·&nbsp;
    <a href="#使用指南">使用指南</a>
    &nbsp;·&nbsp;
    <a href="#ai-agent-任务检测">AI Agent 支持</a>
    &nbsp;·&nbsp;
    <a href="#隐私与权限">隐私与权限</a>
    &nbsp;·&nbsp;
    <a href="#进阶与开发">进阶与开发</a>
    &nbsp;·&nbsp;
    <a href="#卸载">卸载</a>
  </p>
</div>

---

ScreenStay 默认运行在**严格模式**：媒体方面只识别 macOS 右上角「正在播放」列表，AI Agent 方面通过**生命周期 Hook + 本地会话日志**双通道识别任务执行。播放或任务开始后自动创建电源断言，暂停、结束或退出后立即释放——不模拟鼠标键盘，不修改系统节能设置，不联网，也无需申请辅助功能、屏幕录制或麦克风权限。

## 核心特性

### 媒体播放防熄屏

- **仅响应系统播放列表**：严格模式下只认可 macOS 右上角「正在播放」中的媒体，普通提示音、点击音效与后台声音不会误触发。
- **暂停即刻释放**：读取真实的系统 Now Playing 播放状态，暂停后约 `1–3 秒` 自动释放电源断言。
- **可选兼容模式**：关闭严格模式后回退至 `Core Audio + Now Playing` 兼容检测，持续约 `2.5 秒` 以上的音频输出均可触发。

### AI Agent 任务防熄屏

- **覆盖 11 大主流 Agent**：原生支持 **Claude / Claude Code、Codex / ChatGPT、Antigravity、Gemini、Cursor、DeepSeek Harness、WorkBuddy、Trae / Trae CN、Qoder / Qoder CN、ZCode、豆包工作**。
- **两种电源策略可选**：默认在任务运行期间保持屏幕常亮，也可切换为「仅防系统休眠（允许屏幕熄灭）」，任务结束后自动交还系统。
- **防卡死三重兜底**：支持正常结束防抖释放、父进程 PID 存活探查自动回收，以及等待确认宽限与硬 TTL 超时释放。

### 原生 macOS 菜单栏体验

- **极简交互**：左键单击菜单栏图标即时开启 / 关闭，右键打开完整设置菜单，内置「影响熄屏的应用」排查列表。
- **系统原生实现**：按需创建 `PreventUserIdleDisplaySleep` 与 `PreventUserIdleSystemSleep` 电源断言，通过 `SMAppService` 注册开机自启。
- **通用二进制**：当前版本 `1.3.6`（Build 16），支持 macOS 13 及以上，原生适配 Apple Silicon 与 Intel。

## 安装

### 方式一：下载 DMG 安装包（推荐）

1. 前往 [GitHub Releases](https://github.com/zzerfu/ScreenStay-mac/releases/latest) 下载 `ScreenStay-1.3.6.dmg`。
2. 双击 DMG，将 **ScreenStay** 拖入「应用程序」文件夹。
3. 打开应用，菜单栏右上角会出现显示器图标。

### 方式二：使用 ZIP 或安装脚本

- 下载 [ScreenStay-1.3.6.zip](https://github.com/zzerfu/ScreenStay-mac/releases/download/v1.3.6/ScreenStay-1.3.6.zip)，解压后移至 `/Applications`。
- 或克隆仓库后双击 `install.command`，脚本会自动安装到 `/Applications` 并启动。

> [!TIP]
> 当前发布包使用 ad-hoc 签名。首次打开如果被 macOS Gatekeeper 拦截，请在「系统设置 → 隐私与安全性」中点击「仍要打开」，或在终端执行：
>
> ```bash
> xattr -dr com.apple.quarantine /Applications/ScreenStay.app
> ```

## 使用指南

### 状态栏图标说明

| 图标状态 | 含义 |
| --- | --- |
| 显示器 + 🟢 绿点 | 媒体播放或 Agent 执行中，屏幕保持常亮 |
| 显示器 + 🔵 蓝点 | Agent 执行中，且已切换为「仅防系统休眠（允许熄屏）」 |
| 显示器 + 🟠 橙点 | 检测到活动任务，但电源策略应用失败或正在应用 |
| 显示器（无圆点） | 总开关已开启，等待媒体播放或 Agent 任务 |
| 显示器变暗 | 总开关已关闭，不会阻止休眠 |

### 快捷操作与菜单项

| 操作 / 菜单项 | 说明 |
| --- | --- |
| 左键单击菜单栏图标 | 立即开启或关闭防熄屏 |
| 右键 / `Control` + 单击 | 打开状态与设置菜单 |
| 菜单 → 保持屏幕常亮 | 总开关，与单击图标等价 |
| 菜单 → 仅系统媒体播放时触发 | 严格模式开关，默认开启 |
| 菜单 → 检测 AI Agent 任务 | 开启 / 关闭 Agent 任务检测 |
| 菜单 → AI Agent 接入管理 ▸ | 查看各 Agent 状态、一键接入或移除 Hook、切换仅防休眠策略 |
| 菜单 → 开机自动启动 | 注册或取消系统登录项 |

### 菜单结构示例

```text
正在执行 · Claude / Claude Code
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

### 排查其他阻止熄屏的应用

右键菜单会列出当前持有 `NoDisplaySleepAssertion` 或 `PreventUserIdleDisplaySleep` 的其他应用。如果列表为空，说明没有其他进程在阻止熄屏；若屏幕未按系统设定时间熄灭，可以先从这里排查。

> [!NOTE]
> ScreenStay 仅阻止空闲熄屏与系统休眠；手动锁屏、合盖、低电量等情况仍按 macOS 自身策略执行。macOS 会汇总所有应用的电源断言，ScreenStay 无法取消其他应用的请求。

## AI Agent 任务检测

ScreenStay 以**零侵入、零敏感权限**方式支持以下 11 个主流 AI Agent：

| Agent | 主力接入方式（Hook） | 补充会话目录监听 |
| --- | --- | --- |
| Claude / Claude Code | `~/.claude/settings.json` | `~/.claude/projects/`、`~/Library/Application Support/Claude*/local-agent-mode-sessions/`（兼容 Claude 桌面端） |
| Codex / ChatGPT | `~/.codex/hooks.json` | `~/.codex/sessions/` |
| Antigravity | `~/.gemini/config/hooks.json` | `~/.gemini/antigravity*/brain/` |
| Gemini | —（纯零配置） | `~/Library/Caches/com.google.GeminiMacOS/Logs/diagnostic*.log`（仅监控本地文件/命令处理，默认零配置） |
| Cursor | `~/.cursor/hooks.json` | — |
| DeepSeek Harness | `~/.dsh/screenstay-hooks.json`（可选挂载 Cordis） | `~/.dsh/sessions/`（默认零配置） |
| WorkBuddy | `~/.workbuddy/settings.json` | — |
| Trae / Trae CN | `~/.trae/hooks.json`、`~/.trae-cn/hooks.json`（需在 Trae 设置开启全局 Hooks） | `~/Library/Application Support/Trae*/logs/`（默认零配置） |
| Qoder / Qoder CN | `~/.qoder/settings.json`、`~/.qoder-cn/settings.json` | `~/.qoder/projects/`、`~/.qoder-cn/projects/` |
| ZCode | `~/.zcode/cli/config.json` | — |
| 豆包工作（DoubaoWork） | —（纯零配置） | `~/Library/Application Support/DoubaoWork/sdk_storage/log/saman_frontend_*.log`（默认零配置） |

### 机制与可靠性保护

- **非阻塞 Hook 上报**：`ScreenStay --hook <agent> <event>` 在启动 `NSApplication` 之前以纯 POSIX 执行，通过非阻塞 Unix Domain Datagram 发送轻量事件包后立即返回；即使 ScreenStay 未运行也直接放行，绝不阻塞或卡死 Agent。
- **严格不干预权限**：不挂载 `PreToolUse`，永不输出任何放行工具权限的字段。
- **三重防卡死释放保护**：
  1. 正常完成（`Stop` / `SessionEnd`）经防抖后立即释放；
  2. 通过父链解析绑定 Agent PID，进程被 `Ctrl+C` 或强杀时由定时探活自动回收；
  3. 进入等待人工确认（`Notification` / `PermissionRequest`）后缩短为 `2 分钟` 宽限，运行期设 `20 分钟` 硬 TTL 兜底（子进程或会话日志有新活动时自动续期）。
- **无损配置写入**：通过「AI Agent 接入管理」首次写入配置前自动生成 `.screenstay.bak` 备份，仅增删 ScreenStay 自身条目；若 `hooks` 字段或目标事件非兼容数组结构，则直接跳过并提示，不破坏原有 Hook 与配置。

## 隐私与权限

- **完全离线**：不联网，不上传播放记录、对话内容或设备信息。
- **零敏感权限**：不需要辅助功能、屏幕录制或麦克风权限。
- **最小化本地读取**：仅只读访问系统播放状态、进程音频状态、本机进程存活状态与电源断言；Hook 与会话监听仅读取最小结构字段（事件名、会话 ID、状态位），不读取或留存提示词与回复正文。
- **纯本地偏好**：所有设置均保存在本机 `UserDefaults`（`com.zzerfu.ScreenStay`）中。

## 进阶与开发

<details>
<summary><strong>媒体检测原理与已知限制</strong></summary>

严格模式使用两层只读查询：

1. **系统 Perl 辅助器**
   - 通过 `/usr/bin/perl` 加载内置的极小 dylib。
   - 调用 `MRMediaRemoteGetNowPlayingApplicationIsPlaying`，读取系统真实的播放 / 暂停状态。
2. **JXA 辅助脚本**
   - 使用 `MRNowPlayingRequest` 读取应用名、标题、PID 和 Bundle ID，用于菜单展示。

如果系统 Perl 不可用，则回退到以下组合判断：

- `PlaybackRate`
- 播放器进程的 `kAudioProcessPropertyIsRunningOutput`
- 播放器元数据中的 `isCurrentlyPlaying`

确认处于活动状态后，应用按需创建两个 IOPM 电源断言（`PreventUserIdleDisplaySleep`、`PreventUserIdleSystemSleep`），可通过以下命令验证：

```bash
pmset -g assertions | grep ScreenStay
```

> [!NOTE]
> macOS 15.4 之后，普通第三方 App 直接调用 MediaRemote C 接口或 `MRNowPlayingRequest` 类属性会返回过期的 `Paused`。ScreenStay 使用系统 Perl 作为受信任的读取进程，不申请辅助功能、屏幕录制或麦克风权限。

#### 已知限制

- 如果播放器没有向系统登记 Now Playing，严格模式不会触发；可关闭「仅系统媒体播放时触发」，回退到音频兼容检测。
- 极少数情况下系统 Perl 不可用，会回退到组合判断，暂停后的释放可能稍晚。
- 完全静音且没有登记 Now Playing 的视频仍可能无法识别。
- 移动 App 位置后，已注册的开机自启可能指向旧路径；关闭再重新打开一次「开机自动启动」即可。

</details>

<details>
<summary><strong>命令行诊断与管理（CLI）</strong></summary>

```bash
# 查看版本号
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --version

# 观察 10 秒检测状态（媒体 + Agent）与电源断言
/Applications/ScreenStay.app/Contents/MacOS/ScreenStay --diagnose 10

# 查看 11 个 Agent 的接入与日志监听状态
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

播放音乐时，`--nowplaying` 的典型输出如下：

```text
perlAvailable=true
perlIsPlaying=true
source=jxa
isPlaying=true
playbackRate=1.0
app=网易云音乐
title=歌曲名
```

其中 `perlIsPlaying` 为最终判定依据，JXA 部分用于读取应用名与曲目元数据。

</details>

<details>
<summary><strong>从源码构建与项目结构</strong></summary>

#### 构建要求

macOS 13 及以上，已安装 Command Line Tools（`swiftc`、`clang`、`codesign`、`iconutil`）。

#### 编译与打包

```bash
git clone https://github.com/zzerfu/ScreenStay-mac.git
cd ScreenStay-mac
./build.sh
open ScreenStay.app
```

`build.sh` 会自动完成以下工作：

- 分别编译 `arm64` 与 `x86_64` 并通过 `lipo` 合并为通用二进制；
- 编译内置 Perl 辅助器与 Objective-C 桥接层；
- 生成 `ScreenStay.app`，在 `/tmp` 完成 ad-hoc 签名并校验签名与 `Info.plist`。

可选操作：

```bash
# 重新生成应用图标（需要 Python Pillow）
python3 scripts/make_icon.py

# 重新打包 ZIP 与 DMG
./package.sh
```

#### 项目结构

```text
ScreenStay-mac/
├── README.md
├── CHANGELOG.md
├── build.sh                     # 编译通用二进制与构建 .app
├── package.sh                   # 生成 ZIP 与 DMG 安装包
├── install.command              # 本地一键安装脚本
├── dist/                        # 预构建安装包（DMG / ZIP）
├── Sources/
│   ├── main.swift               # CLI 入口与应用启动
│   ├── AppDelegate.swift        # 菜单栏图标与右键菜单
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
│   ├── dmg-background.png
│   └── dmg-background@2x.png
└── scripts/
    ├── make_icon.py
    ├── make_dmg_background.py
    └── create-dmg/
```

</details>

<details>
<summary><strong>签名、公证与对外分发</strong></summary>

自用无需额外准备，当前 DMG 使用 ad-hoc 签名即可。若需公开发布给其他用户，建议准备：

1. Apple Developer Program 账号；
2. Developer ID Application 证书；
3. 使用 hardened runtime 签名 App，并通过 `notarytool` 公证；
4. 对 DMG 签名公证后使用 `stapler` 装订票据。

否则 Gatekeeper 会提示「无法验证开发者」，用户需要手动右键打开或移除 quarantine 属性。

```bash
codesign --force --deep --options runtime --timestamp \
  --sign "Developer ID Application: Your Name (TEAMID)" ScreenStay.app

ditto -c -k --keepParent ScreenStay.app /tmp/ScreenStay.zip
xcrun notarytool submit /tmp/ScreenStay.zip --keychain-profile "AC_PASSWORD" --wait
xcrun stapler staple ScreenStay.app
```

> [!NOTE]
> 本应用使用 MediaRemote 读取 Now Playing 信息，不适合提交 Mac App Store；通过 Developer ID 在 App Store 之外独立分发不受影响。

</details>

## 卸载

1. 右键菜单栏图标，取消勾选「开机自动启动」。
2. （如曾接入 AI Agent Hook）在「AI Agent 接入管理」中移除，或执行 `--uninstall-agent-hooks`。
3. 选择「退出 ScreenStay」。
4. 删除 `/Applications/ScreenStay.app`。
5. 可选：清理本机偏好设置：

```bash
defaults delete com.zzerfu.ScreenStay
```

## 相关链接

- [产品官网（tools.zzerfu.cn）](https://tools.zzerfu.cn/ScreenStay/)
- [GitHub Releases 下载页](https://github.com/zzerfu/ScreenStay-mac/releases)
- [更新记录（CHANGELOG）](CHANGELOG.md)
- [ScreenStay Windows 版](https://github.com/zzerfu/ScreenStay-win)
