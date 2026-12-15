# PauliBot 端云通信协议

[← 返回 PauliBot 项目总览](../README.zh-CN.md) · [English](README.md) | 简体中文

PauliBot 客户端（macOS）与云端服务端之间的每一条公开消息均在此定义，消息结构采用 **JSON Schema（Draft 2020-12）** 描述。

这套协议聚焦 **Agent 会话与设备能力边界**：客户端提交用户输入并提供受控的设备读屏、操作、命令与文件能力，云端返回执行进度、界面提示与提问。协议不包含模型名称、用量、思考原文或服务端内部实现细节。

## 三条通信通道

| 通道 | 职责 | 协议定义 |
|---|---|---|
| 账号与认证 | 邮箱密码登录获取会话，并换取短期 JWT（端点由服务端 `/v1/auth-config` 下发） | 标准 OAuth 2.0 / OIDC + 账号会话流程，客户端实现见 `client/Sources/paulibot/Auth.swift` |
| `wss://<域名>/v1/connect` | Agent 会话、命令、事件与设备能力调用 | 详细规范见 [connect-api.md](connect-api.md)，消息结构见四份 `connect.*.schema.json` |
| `wss://<域名>/v1/asr` | 流式语音识别（JSON 控制帧 + PCM 二进制音频帧） | 详细规范见 [asr-api.md](asr-api.md)，消息结构见 [asr.schema.json](asr.schema.json) |

两条 WebSocket 通道均在握手时通过 `Authorization: Bearer <JWT>` 携带凭据（自建测试环境亦支持静态访问 Token），鉴权失败直接返回 HTTP `401`。

## 文件索引

| 文件 | 说明 |
|---|---|
| [connect-api.md](connect-api.md) | `/v1/connect` 完整规范（版本协商与 4005 语义、帧续传、命令/事件边界、`voice` 元数据、`ask`/`answer` 与控制命令） |
| [connect.frames.schema.json](connect.frames.schema.json) | `/v1/connect` WebSocket 外层传输帧（`hello`、`ready`、`resumed`、`error`、`ack`、`rpc`、`open`、`data`、`close`、`exit`、`bye`） |
| [connect.commands.schema.json](connect.commands.schema.json) | `/v1/connect` 客户端发往云端的 `rpc` 命令 |
| [connect.events.schema.json](connect.events.schema.json) | `/v1/connect` 云端下发给客户端的 `rpc` 事件 |
| [connect.device.schema.json](connect.device.schema.json) | `/v1/connect` 设备能力调用与回执（`data` 帧载荷） |
| [asr-api.md](asr-api.md) | `/v1/asr` 完整规范（握手、状态机、二进制音频帧、限流与上限、错误码与重试） |
| [asr.schema.json](asr.schema.json) | `/v1/asr` 文本控制帧 Schema |

## JSON Schema 约定

- 每份 Schema 文件最外层的 `oneOf` 列出其定义的全部消息类型，具体定义位于 `$defs` 中。
- **默认严格校验**：协议自定义消息均声明 `additionalProperties: false`，未知字段视为非法。两处例外：
  - `result_observe`（读屏结果）：字段体量较大且演进频繁，当前只约束顶层与核心字段。
  - `/v1/asr` 服务端下行消息：客户端需忽略未知字段与未知 `type`，以保证服务端向后兼容升级。
- 每条消息定义均附带 `examples`（必须通过校验），关键安全/边界约束附带 `x-invalid`（必须校验失败）。
- `x-from` 标注消息发送方向（`client` / `cloud` / `both`），仅在同一文件包含双向消息时标注。
- `x-status: draft` 用于标注尚未上线的草案定义（当前正式协议中无草案条目）。
- 设备调用的响应载荷 `reply.result` 随方法名不同而异，各方法的返回结构分别定义在 `result_<方法名>` 中。

## 客户端协议校验

构建客户端 Release 二进制后，可直接运行独立的协议一致性测试（零外部依赖，不需要连服务端）：

```bash
node --test tests/helper-wire-schema.test.mjs
```

该测试会驱动真实客户端代码路径（`paulibot wire-samples`），逐条校验客户端实际发出的命令是否符合 `connect.commands.schema.json`，并核对客户端源码中构造的全部命令类型均已在 Schema 中定义。

说明：

- `result_observe` / `result_act` / `result_shot` 等依赖真实 macOS 辅助功能与屏幕录制权限的返回结构，不在无头自动化测试中实时采样。
- `get_state` 与 `pause` / `resume` 的命令名由源码扫描覆盖，语音暂停/恢复时序由 `paulibot selfcheck` 覆盖。
