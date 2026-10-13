# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目概述

ClaudeCodeMonitor 是一款 macOS 菜单栏应用，用于监控 Claude Code 的使用统计。使用 SwiftUI + MenuBarExtra 实现，读取 `~/.claude/` 目录下的本地数据文件，展示活动统计、Token 消耗、模型分布、项目排行和 API 配额。

## 构建与运行

```bash
# 一键构建（regenerate xcodeproj + xcodebuild Release + 拷贝到 build/
# + 安装到 /Applications + lsregister 刷新注册 + 启动 App）
./build.sh

# 或手工流程
xcodegen generate
xcodebuild -project ClaudeCodeMonitor.xcodeproj -scheme ClaudeCodeMonitor -configuration Release build
```

- 需要 macOS 14.0+，Xcode 16.0+，Swift 6.0+
- 需要 `brew install xcodegen`（v2.44+）
- **xcodeproj 不入库**：从 `project.yml` 由 xcodegen 生成，已在 `.gitignore`
- 签名配置在 `project.local.yml`（gitignored）— 第一次 clone 后 `cp project.local.example.yml project.local.yml` 填入自己的 Apple Dev cert / Team ID
- 无第三方依赖，仅使用 Apple 框架（SwiftUI, Charts, Security, ServiceManagement）

## 架构核心

### 数据流

```
菜单栏 onAppear（点状态栏图标）/ Usage 区刷新按钮
  ↓
SessionParser (session JSONL 解析)  +  UsageAPI (OAuth 配额，30 min 节流)
  ↓
MonitorStore (@Observable, MainActor)
  ↓
Views (SwiftUI Charts + MenuBarExtra)
```

### 状态管理

`MonitorStore` 是核心状态管理类，使用 `@Observable` 宏（Observation 框架）。它整合了：
- 纯按需数据加载：只在打开菜单栏面板时加载，**没有启动加载、没有后台 timer、没有文件监控**
- 数据解析与派生属性（todayActivity, last7Days, hourlyDistribution 等）
- OAuth 配额节流：`loadUsage()` 30 分钟内只真实调一次；刷新按钮走 `loadUsage(force: true)` 跳过节流；429 退避期内两者都不发请求

### API 配额

`UsageAPI` 从多个来源读取 OAuth Token（优先级）：
1. `CLAUDE_CODE_OAUTH_TOKEN` 环境变量
2. macOS Keychain（`Claude Code-credentials`）
3. `~/.claude/.credentials.json` 文件

调用 `https://api.anthropic.com/api/oauth/usage` 获取三类配额数据。

### 菜单栏 App 设置

- 使用 `MenuBarExtra` with `.menuBarExtraStyle(.window)` 支持复杂布局
- `NSApplication.shared.setActivationPolicy(.accessory)` 不显示 Dock 图标
- 开机启动通过 `SMAppService.mainApp` 实现

**不要加回后台轮询**：配额接口是用 Claude Code 的 OAuth token 在官方客户端之外调用的，调用次数越少越好。新增任何自动触发 `loadUsage()` 的入口前先确认。

## macOS 陷阱

⚠️ **App 不要沙盒**。沙盒 + `home-relative-path` 例外仍无法 `readdir(~/.claude/projects/)`。

## 数据源

| 文件 / 目录 | 格式 | 内容 | 解析器 |
|------|------|------|------|
| `~/.claude/projects/<project>/*.jsonl` | JSONL | 各项目 session 消息流，按 requestId 去重 assistant | `SessionParser` |
| `~/.claude/history.jsonl` | JSONL | 提示词历史、项目路径、会话ID、时间戳 | `HistoryParser` |
| `~/.claude/session-env/` | 目录 | 活跃会话（目录数 = 并发会话数） | 直接 ls |

`stats-cache.json` 已不再读取（commit b8cea6a 改为 SessionParser 直接解析 JSONL）。

## 项目布局

| 路径 | 用途 |
|---|---|
| `project.yml` | XcodeGen 配置；改完跑 `xcodegen generate` |
| `Sources/ClaudeCodeMonitor/` | App target 源码 |
| `ClaudeCodeMonitor.entitlements` | App entitlements（当前空，不沙盒） |
| `assets/AppIcon.icns` | App 图标，xcodegen 通过 `resources:` 打包 |
| `build.sh` | 一键 xcodegen + xcodebuild + 拷贝 .app |

## 关键注意事项

- 所有 Model 类型必须符合 `Sendable` 协议（Swift 6 严格并发检查）
- 沙盒下 `FileManager.homeDirectoryForCurrentUser` 和 `NSHomeDirectoryForUser` **都返回 container home**；要拿真实 `~`，直接拼 `/Users/\(NSUserName())`（见 `Utilities/Constants.swift`）
- `~/.claude/projects/` 下数十个目录、上千 JSONL 文件，`SessionParser.parse()` 必须在后台线程执行
- Token 值可能非常大（cache tokens 可达数十亿），使用 `Int`（64位）
- `hourCounts` 的 key 是字符串（"0"~"23"），不是连续的，展示时需补全
- OAuth 配额节流 30 min（`MonitorStore.usageMinInterval`）；429 退避至少 15 min
