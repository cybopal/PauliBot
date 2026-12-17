<div align="center">

# PauliBot

**来自 [CyboPal Lab](https://lab.cybopal.com/) 的 Computer Use + Robot Use 全双工全模态 AI 助手**

**PauliBot 提供与 [OpenAI Skydive](https://openai.com/index/meet-skydive/) 类似的 Mac 语音操作体验，优先读取界面文字和控件信息，按需使用截图，减少视觉 token 消耗。**

[![申请 Private Beta 内测](https://img.shields.io/badge/Private%20Beta-%E7%AB%8B%E5%8D%B3%E7%94%B3%E8%AF%B7-7856a1?style=for-the-badge)](https://lab.cybopal.com/products/paulibot/apply)
[![CyboPal Lab](https://img.shields.io/badge/CyboPal%20Lab-lab.cybopal.com-183047?style=for-the-badge)](https://lab.cybopal.com/)

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-2563eb?logo=apple&logoColor=white)](client/README.zh-CN.md#环境要求)
[![Swift 6.2+](https://img.shields.io/badge/Swift-6.2%2B-e65328?logo=swift&logoColor=white)](client/README.zh-CN.md#环境要求)
[![Apple Silicon · Intel](https://img.shields.io/badge/CPU-Apple%20Silicon%20%C2%B7%20Intel-455a73)](client/README.zh-CN.md#环境要求)
[![许可证 Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-2d6a4f)](LICENSE)

[English](README.md) | 简体中文

</div>

---

## 项目简介

**PauliBot**（`cybopal/PauliBot`）是由 [CyboPal Lab](https://lab.cybopal.com/)（[CyboPal](https://cybopal.com)）开发的 **Computer Use + Robot Use** 交互式 AI 助手，旨在将全双工全模态交互与真实世界执行能力结合起来，覆盖桌面电脑与具身机器人场景。

我们采用**渐进式开源**路线对外开放 PauliBot：

- **当前已开源：** 原生纯 Swift **macOS 客户端**（[`client/`](client/README.zh-CN.md)，用户 Mac 上无需额外安装 Node.js 或 Python 运行时）、公开 `/v1/connect` 与 `/v1/asr` 端云通信协议（[`protocol/`](protocol/README.zh-CN.md)）、独立打包与签名脚本（`bin/build-app`）以及零第三方依赖的客户端独立测试（`tests/`）。
- **渐进演进：** 全双工全模态实时交互、多平台与具身适配（**Windows**、**Linux**、**Robot Use**）、**PauliBot Agent（社区版）**，以及通过独立仓库开源的评测 **Benchmark**，统一见 [开源 Roadmap](#开源-roadmap)。

> 想直接体验 PauliBot？**[点击申请 Private Beta 内测 →](https://lab.cybopal.com/products/paulibot/apply)**  
> 了解更多研究动态与产品，欢迎访问 **[CyboPal Lab 官网 →](https://lab.cybopal.com/)**

---

## 核心功能（macOS 客户端）

- **轻量非侵入桌面伴侣（Pauli）**
  - 常驻屏幕角落、可自由拖动的桌面形象 **Pauli**，配合实时表情反馈、可展开的步骤进度气泡以及任务运行时的 Metal 屏幕边缘流动光效，让每一步执行清晰可见。
  - 采用非激活面板（Non-activating Panel）设计，不抢占当前被操作应用的窗口与键盘焦点。
- **语音优先交互（Voice-First）**
  - 支持随时通过全局快捷键（默认 `⌥C`，支持按住说话或单击切换）或输入框话筒按钮发起语音任务。
  - 内置本地音频前处理与 WebRTC 语音活动检测（`CFVAD` / `libfvad`），提供实时字幕条、任务执行中语音插话补充，以及免触屏语音确认或停止。
- **原生 macOS Computer Use 执行层**
  - 单个纯 Swift 可执行文件（`paulibot`）内置浮窗交互面板、macOS 辅助功能读屏、按需屏幕录制截图与 OCR、桌面动作执行以及同进程设备通信链路。
- **安全边界与随时接管**
  - 严格按 macOS 规范申请**辅助功能**、**屏幕录制**与**麦克风**权限，并在设置页提供清晰的权限状态检查。
  - 对付款、登录、验证码、永久删除、系统安全与隐私设置等高风险动作支持人工接手或弹窗确认。
  - **随时停止任务：** 任务执行期间随时按下全局停止快捷键（默认 `⌥X`）、点击状态气泡上的红色「停止」按钮或右键 Pauli，即可向服务端发送 `abort` 控制指令中止任务（并一并放弃正在进行的语音录音）。
  - 在编译期严格隔离三档构建形态（`customPackaged`、`officialLocked`、`devLocalControl`），保护用户凭据与系统权限边界（详见 [SECURITY.md](SECURITY.md)）。

---

## MacArena 任务实录对比

**Skydive**（左）和 **PauliBot**（右）在同一台 Mac 上执行相同的英文指令。两侧从提交指令时开始原速同步播放，保留全部等待时间。点击预览可观看高清原片。

| 任务 | ▶&nbsp;点&nbsp;击&nbsp;观&nbsp;看&nbsp;原&nbsp;片 | Skydive | PauliBot |
|---|:---:|---:|---:|
| `#40` 启动会改期 | [<img src="assets/macarena/40.webp" width="480" alt="播放 MacArena 第 40 题对比视频">](https://lab.cybopal.com/play/macarena-40) | 28.93 s | **17.76 s** |
| `#44` 移动「买牛奶」提醒 | [<img src="assets/macarena/44.webp" width="480" alt="播放 MacArena 第 44 题对比视频">](https://lab.cybopal.com/play/macarena-44) | **11.23 s** | 13.45 s |

<details>
<summary>展开查看另外 3 组对比</summary>

| 任务 | ▶&nbsp;点&nbsp;击&nbsp;观&nbsp;看&nbsp;原&nbsp;片 | Skydive | PauliBot |
|---|:---:|---:|---:|
| `#49` 将网页保存为 PDF | [<img src="assets/macarena/49.webp" width="480" alt="播放 MacArena 第 49 题对比视频">](https://lab.cybopal.com/play/macarena-49) | 12.46 s | **7.71 s** |
| `#22` 将 Obsidian 切换到浅色模式 | [<img src="assets/macarena/22.webp" width="480" alt="播放 MacArena 第 22 题对比视频">](https://lab.cybopal.com/play/macarena-22) | **6.89 s** | 16.21 s |
| `#25` 在备忘录中保存蛋糕食谱 | [<img src="assets/macarena/25.webp" width="480" alt="播放 MacArena 第 25 题对比视频">](https://lab.cybopal.com/play/macarena-25) | **10.96 s** | 16.98 s |

保存 PDF 一项选取了 PauliBot 七次录制中最快的一次。

</details>

表中耗时从提交指令算到任务完成，仅代表这五组精选实录。[查看原始指令和结果核验记录](https://lab.cybopal.com/paulibot#macarena)。

---

## 整体架构

PauliBot 采用**实时交互与异步执行解耦**的完整系统设计：上方非阻塞的**全双工全模态实时链路**负责连续音视频感知、交互与原生打断，下方**异步委派与执行平面**负责长周期规划，并通过统一适配边界驱动 **Computer Use** 与 **Robot Use** 真实世界执行。*（当前开源范围与各阶段演进进度统一见 [开源 Roadmap](#开源-roadmap)。）*

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/architecture-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="assets/architecture-light.svg" />
  <img alt="PauliBot Architecture" src="assets/architecture-light.svg" width="100%" />
</picture>

### 四条核心链路

1. **实时交互链路（全双工全模态直连 / Live Path）**
   - **User Device（Computer / Robot）** 与 **Interaction Model** 通过 WebRTC 建立直连全双工全模态音视频流，支持无轮次自然交互与模型原生打断（barge-in），实时交互通路全程不阻塞。
2. **异步任务委派（跨越异步边界 / Async Delegation）**
   - 当用户意图涉及多步执行、工具调用、目标修正或取消时，**Interaction Model** 经异步 RPC 委派给 **Interaction Runtime**，将长周期推理耗时与实时交互彻底隔离。
   - **Interaction Runtime** 及其内部的 **Execution Coordinator** 统一负责目标版本管理、动作校验、去重、取消确认（Cancel ACK）与单一动作提交权，协同异步 **Task Agent**（长周期规划、多步工具调用、重规划、会话记忆）以及可插拔的 **Computer Use** / **Robot Use** 执行适配器完成落地执行。
3. **旁路状态回注（Sideband Update）**
   - 经核验的执行回执、环境观察与任务进度由 **Interaction Runtime** 经旁路通道回注给 **Interaction Model**，使模型在实时交互中自然反馈进展与结果。
4. **本地急停链路（Local Stop Path）**
   - 用户的停止信号从 **User Device** 直达 **Interaction Runtime**，不经过云端模型往返，确保在用户介入时第一时间于本地取消动作执行。

---

## 仓库模块与快速开始

| 模块 | 说明 | 文档入口 |
|---|---|---|
| `client/` | 原生 macOS 纯 Swift 桌面客户端（`paulibot`）、语音前端（`CFVAD`）、`.lproj` 多语言资源与 Computer Use 执行层 | [client/README.zh-CN.md](client/README.zh-CN.md) |
| `protocol/` | 公开端云通信协议（`/v1/connect` 与 `/v1/asr`，JSON Schema 2020-12） | [protocol/README.zh-CN.md](protocol/README.zh-CN.md) |
| `bin/build-app` | 独立的 macOS `.app` / `.dmg` 打包、验真与签名脚本 | [client/README.zh-CN.md](client/README.zh-CN.md) · [SECURITY.md](SECURITY.md) |
| `tests/` | 零第三方依赖、脱离服务端可独立运行的客户端与协议校验测试 | [client/README.zh-CN.md](client/README.zh-CN.md) |

### 体验 PauliBot（托管 Private Beta）

- **[前往申请 Private Beta 内测](https://lab.cybopal.com/products/paulibot/apply)** — 提供 Apple Developer ID 正式签名与公证的 macOS 14+ 安装包（支持 Apple 芯片 `arm64` 与 Intel `x64`）。

### 从源码编译 macOS 客户端

需要 **macOS 14+**、**Swift 6.2+**（Xcode 26+ 工具链）、**Python 3**，运行独立测试需 **Node.js 22+**：

```bash
(cd client && swift build -c release)   # 编译 Release 二进制
node tests/run-client-tests.mjs         # 运行客户端独立测试
bin/build-app                           # 打包 dist/PauliBot Custom.app
```

完整的目录结构、三档构建形态隔离（`customPackaged` / `officialLocked` / `devLocalControl`）、连接自定义服务端与测试套件说明见 **[client/README.zh-CN.md](client/README.zh-CN.md)**。

---

## 开源 Roadmap

PauliBot 正按阶段逐步向上述完整架构演进。当前已开源能力与后续规划统一在此跟踪：

- [x] **macOS 客户端与公开通信协议（当前已开源）**
  - 纯 Swift macOS Computer Use 客户端（`client/`）、公开 `/v1/connect`（会话命令、事件、设备能力调用与经服务端生效的 `abort` 停止控制，见 [protocol/connect-api.md](protocol/connect-api.md)）与 `/v1/asr`（流式语音识别，见 [protocol/asr-api.md](protocol/asr-api.md)）协议（`protocol/`）、独立打包工具链（`bin/build-app`）及客户端独立测试（`tests/`）。
- [ ] **后续增加全双工全模态**
  - 基于 WebRTC 的全双工全模态实时交互链路、无轮次自然交互与原生打断、旁路状态回注，以及不经云端往返的本地急停链路。
- [ ] **后续增加多平台与 Robot Use 适配**
  - [ ] **Windows**
  - [ ] **Linux**
  - [ ] **Robot Use** 执行适配器（技能、策略与本地机器人控制器对接）
- [ ] **PauliBot Agent（社区版）**
  - 可自托管的异步 Task Agent、Interaction Runtime / Execution Coordinator 与规划循环，支持填入自有模型与语音识别 Key 运行完整闭环。
- [ ] **Benchmark**（独立仓库）
  - 面向交互式 Computer Use 与 Robot Use Agent 的可复现评测基准。

---

## 了解更多：CyboPal Lab

PauliBot 由 **[CyboPal Lab](https://lab.cybopal.com/)** 研发与维护。欢迎访问官网，持续关注最新项目、技术研究与产品发布：

- **CyboPal Lab 官网：** <https://lab.cybopal.com/>
- **PauliBot Private Beta 申请页：** <https://lab.cybopal.com/products/paulibot/apply>
- **隐私政策（Privacy Policy）：** <https://lab.cybopal.com/products/paulibot/privacy>
- **服务条款（Terms of Service）：** <https://lab.cybopal.com/products/paulibot/terms>
- **联系邮箱：** `lab@cybopal.com`

## 贡献与安全

- 提交 Pull Request 前请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。
- 安全边界、签名要求与漏洞反馈通道（`lab@cybopal.com`）见 [SECURITY.md](SECURITY.md)。

## 许可证与商标说明

- 本项目采用 **Apache License 2.0** 开源，详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
- 内嵌于 `client/Sources/CFVAD/` 的 WebRTC `libfvad` 遵循 **BSD-3-Clause** 许可证（见 [client/Sources/CFVAD/LICENSE](client/Sources/CFVAD/LICENSE)）。
- **商标与形象声明**：「PauliBot」、「CyboPal」以及「Pauli」桌宠形象属于 CyboPal 的商标与品牌资产；Apache-2.0 许可证不授予商标使用权，详见 [NOTICE](NOTICE)。
