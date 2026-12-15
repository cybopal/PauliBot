# PauliBot macOS 客户端

[← 返回 PauliBot 项目总览](../README.zh-CN.md) · [English](README.md) | 简体中文

**PauliBot** 原生 macOS 桌面客户端，完全采用纯 Swift 编写，用户 Mac 上无需额外安装 Node.js 或 Python 运行时。单个可执行文件（`paulibot`）内置浮窗交互面板、带内嵌 WebRTC 语音活动检测（`CFVAD`）的语音输入、macOS 辅助功能 / 屏幕录制读屏、桌面动作执行以及同进程设备通信链路。

## 目录结构

```text
client/
├── Package.swift               # SwiftPM 包清单（包名：PauliBot）
├── Sources/
│   ├── paulibot/               # 应用界面、设备链路、登录认证、语音与读屏源码
│   │   └── Resources/          # 标准 macOS .lproj 本地化资源（en、zh-Hans）
│   ├── CL10nFallback/          # 内嵌英文兜底本地化表
│   └── CFVAD/                  # 内嵌 WebRTC libfvad（BSD-3-Clause）
├── packaging/
│   └── PauliBot.entitlements.plist
└── scripts/
    └── make-icon.swift
```

## 环境要求

- **macOS 14（Sonoma）及以上**（Apple 芯片或 Intel）
- **Swift 6.2 及以上**（Xcode 26+ / Swift 6.2+ 工具链）
- **Python 3**（`bin/build-app` 打包后验真需要）
- **Node.js 22+**（仅运行 `tests/` 下的独立自动化测试时需要）

## 编译与打包

以下命令均在仓库根目录执行：

### 1. 编译 Release 二进制

```bash
(cd client && swift build -c release)
```

### 2. 打包 macOS `.app` 应用

```bash
bin/build-app
```

默认情况下，`bin/build-app` 产出 **`customPackaged`** 形态（`dist/PauliBot Custom.app`，Bundle ID `com.cybopal.paulibot.custom`，配置目录 `~/.paulibot-custom`），默认分区为海外版（`--edition intl`；国内版可传 `--edition cn`）。

客户端在编译期严格隔离三档构建形态（完整威胁模型与签名要求见 [SECURITY.md](../SECURITY.md)）：

| 构建形态 | 命令 | Bundle ID 与应用名 | 配置目录 | 服务器配置 |
|---|---|---|---|---|
| **自定义/社区打包版**（`customPackaged`，默认） | `bin/build-app` | `com.cybopal.paulibot.custom` / `PauliBot Custom.app`（支持 `--bundle-id` 与 `--app-name`） | `~/.paulibot-custom` | 在「设置 › 服务器」选择官方云端或自定义服务器 |
| **官方锁定版**（`officialLocked`） | `bin/build-app --lock-official-cloud` | `com.cybopal.paulibot` / `PauliBot.app` | `~/.paulibot` | 锁定连接对应分区官方云端，忽略 `server.json` 与开发环境变量 |
| **本地开发版**（`devLocalControl`） | `bin/build-app --enable-local-control`（仅本机无签名开发） | `com.cybopal.paulibot.dev` / `PauliBot Dev.app` | `~/.paulibot-dev` | 允许官方或自定义服务器，开放环境变量覆盖与完整本地 `ctl` |

> **分发与签名提醒**：本地直接运行 `bin/build-app`（不传 `--sign`）产出的是临时签名（ad-hoc）包，仅限本机开发测试。向外分发前请务必阅读 [SECURITY.md](../SECURITY.md)，并使用你自己的 Apple Developer ID（`--sign`、`--notarize`、`--bundle-id`、`--app-name`）正式签名并公证。

## 连接服务端

- **官方云端（Private Beta）：** **[前往申请 Private Beta 内测](https://lab.cybopal.com/products/paulibot/apply)** 获取托管体验账号。官方版本默认通过 HTTPS/WSS 连接 `pauli-bot.cybopal.bot`（`intl`）或 `pauli-bot.cybopal.net`（`cn`），使用 OAuth 2.0 / OIDC 账号登录。
- **自定义 / 自建服务端：** 在 `customPackaged` 或 `devLocalControl` 形态下，打开 **设置 › 服务器** 填写域名或 IP、端口、TLS 开关及认证方式（账号登录或静态访问 Token）。
  - 在两档打包形态（`officialLocked` 与 `customPackaged`）下，非回环地址的账号登录始终强制启用 **HTTPS/TLS** 并要求 `/v1/auth-config` 严格同源；仅 `devLocalControl` 本地开发形态支持通过 `PAULIBOT_ALLOW_INSECURE_DEV_HTTP=1` 显式放行非回环明文 HTTP 账号登录（详见 [SECURITY.md](../SECURITY.md)）。
  - 连接任何非官方服务器时，界面与菜单栏会展示常驻非官方标识，且每次启动均须在面板内点击内存态确认卡片后才会建立连接或发送凭据。
  - 自建服务端请对照公开通信协议实现：[protocol/README.zh-CN.md](../protocol/README.zh-CN.md)、[protocol/connect-api.md](../protocol/connect-api.md) 与 [protocol/asr-api.md](../protocol/asr-api.md)。

## 运行独立测试

所有独立测试均不触碰真实屏幕、不需要系统辅助功能权限、也不连接线上服务：

```bash
(cd client && swift build -c release)
node tests/run-client-tests.mjs
```

测试套件包括：
- `tests/helper-selfcheck.test.mjs`：运行 `paulibot selfcheck`，覆盖全部三档 `BuildMode` 的 CLI/socket/环境变量隔离策略、`.lproj` 资源加载与免重启实时切换语言、`ServerConfig` 校验、`Auth.checkConfig` 同源与 HTTPS 规则、`Edition` 与 `Apps.isSelf`、语音状态机与界面安全校验。
- `tests/helper-i18n.test.mjs`：校验 `en.lproj` 与 `zh-Hans.lproj` 的 `Localizable.strings` 语法（`plutil -lint`）、key 与占位符严格一致，以及 Swift 源码中全部 `L(...)` 调用无缺失、无孤儿 key。
- `tests/helper-backend-client.test.mjs`：直接编译真实 `BackendClient.swift` 对抗确定性测试驱动，验证连接切换、停止与迟到事件屏蔽时序。
- `tests/helper-wire-schema.test.mjs`：运行 `paulibot wire-samples`，逐条核对真实客户端发出的命令是否符合 `protocol/connect.commands.schema.json`，并核对 Swift 源码中的命令名全集。

**阶段一已知测试范围说明**：覆盖 `DeviceLink` 断线重连序号补发与 `dev_*` 远端执行联调的集成测试依赖服务端运行时，阶段一暂不包含在本独立仓中；将在社区版 Agent 运行时开源时一并补齐。

## 许可证

- 本项目采用 **Apache-2.0** 开源（见 [LICENSE](../LICENSE) 与 [NOTICE](../NOTICE)）。
- 内嵌于 `Sources/CFVAD/` 的 WebRTC `libfvad` 遵循 **BSD-3-Clause** 许可证（见 [Sources/CFVAD/LICENSE](Sources/CFVAD/LICENSE)）。
