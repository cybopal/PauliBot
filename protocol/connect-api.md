# `/v1/connect` 会话与设备控制协议

本文档定义 PauliBot 客户端与云端服务端在 `/v1/connect` WebSocket 通道上的完整交互语义。各帧与消息的字段约束以同目录下的四份 JSON Schema 为准。

## 1. 连接与认证

```text
GET wss://<域名>/v1/connect
Authorization: Bearer <JWT>
```

- 握手时携带账号登录换取的短期 JWT（或自建测试服务端配置的静态访问 Token）。
- 凭据缺失、无效或过期时，握手阶段直接返回 HTTP `401`。

## 2. 接口版本与握手

客户端连上 `/v1/connect` 后发送的第一条消息必须是 `hello`（新开会话与断线续传均如此），并携带整数版本号 `api`。服务端只接受与自身版本一致的客户端：

| 情况 | 服务端返回帧 | WebSocket 关闭码 | 客户端处理 |
|---|---|---|---|
| 缺少 `api` 或小于服务端版本 | `{"t":"error","code":"client_outdated"}` | `4005` | 停止自动重连，提示用户更新客户端 |
| 大于服务端版本 | `{"t":"error","code":"server_outdated"}` | `4005` | 服务端尚未升级完成，按退避策略稍后重连 |

当前协议版本为 **`2`**：

- 仅当不兼容变更（命令/事件更名、交互流改变）时递增主版本号。
- 新增旧端可安全忽略的可选字段或新事件不递增版本号。

## 3. 帧复用、序号与断线续传

单条 `/v1/connect` 连接上承载四类 Schema 定义：

| Schema 文件 | 内容 | 所属帧 |
|---|---|---|
| [connect.frames.schema.json](connect.frames.schema.json) | 传输帧：握手（`hello` → `ready` / `resumed` / `error`）、确认（`ack`）、带序号业务帧（`rpc`、`open`、`data`、`close`、`exit`、`bye`） | 外层帧 |
| [connect.commands.schema.json](connect.commands.schema.json) | 客户端发往云端的命令：交任务、插话、停止、暂停/恢复、新对话、状态探测、回答提问、读写设置 | `rpc`（客户端 → 云端） |
| [connect.events.schema.json](connect.events.schema.json) | 云端下发的事件：命令回应、任务生命周期、流式文本、步骤标签与摘要、状态、提示、提问与作废 | `rpc`（云端 → 客户端） |
| [connect.device.schema.json](connect.device.schema.json) | 云端对设备能力的调用（读屏、操作、截图、执行命令、文件读写、面板状态）及设备回执 | `data`（双向） |

传输规则：

- 握手帧（`hello` / `ready` / `resumed` / `error`）与 `ack` 不带序号。
- 业务帧（`rpc`、`open`、`data`、`close`、`exit`、`bye`）在各自发送方向上带严格递增序号 `s`（从 `1` 开始）。
- 双方定期发送 `{"t":"ack","a":<已收最大序号>}` 确认已接收进度，用于释放发送侧缓冲。
- 连接中断后，客户端使用 `{"t":"hello","api":2,"resume":"<session>","recv":<已收最大序号>}` 续传；服务端返回 `{"t":"resumed","recv":<已收最大序号>}` 后，双方从对方已确认序号之后重发未确认的业务帧。若会话已不可恢复，服务端返回 `{"t":"error","code":"no_session"}` 并关闭连接（`4003`）。
- `rpc` 与 `data` 帧的 `line` 字段均为单行 JSON 字符串，其结构分别遵循上表对应的 Schema；`data` 帧通过云端分配的连接编号 `c`（经 `open` 建立、`close` 关闭）复用多条设备调用流。

## 4. 命令、事件边界与兼容常量

- **命令白名单**：客户端只能发送 [connect.commands.schema.json](connect.commands.schema.json) 中列出的命令。不在白名单内的命令一律返回固定错误码 `not_allowed`；命令响应中的 `error` 仅返回固定枚举错误码，不包含自由文本或服务端内部报错细节。
- **事件白名单**：云端仅下发 [connect.events.schema.json](connect.events.schema.json) 中列出的事件与字段，不包含模型名称、Token 用量、推理思考原文、内部工具名称与参数、服务端文件路径或原始异常堆栈。
- **API v2 兼容保留常量**：`message_end` 事件中的 `customType` 取值 `cu-report`（面向用户的任务总结汇报）与 `cu-adjust`（执行策略调整摘要）属于 **API v2 线上协议有意保留的常量字符串**，以保持既有客户端与服务端互通；未来若更名，将随协议主版本升级统一变更。

## 5. 语音输入元数据（`voice`）

当用户通过语音发起任务、插话、回答提问或发出停止指令时，客户端发送常规命令（`prompt`、`steer`、`answer`、`abort`），并附带 `voice` 对象：

```json
{
  "type": "prompt",
  "id": "gui-4",
  "message": "打开计算器",
  "voice": {
    "recognition_id": "asr_7f3a9c2e41d8",
    "device_type": "builtin",
    "started_ms": 1765350000000,
    "speech_ended_ms": 1765350002100
  }
}
```

规则：

- `voice` 只包含四个由客户端采集的字段：
  - `recognition_id`：对应本次语音识别在 `/v1/asr`（见 [asr-api.md](asr-api.md)）获得的 `started.id`。
  - `device_type`：麦克风类别枚举（`builtin` / `bluetooth` / `usb` / `other`），不上报硬件设备名称。
  - `started_ms`：客户端开始录音的 Unix 毫秒时间戳。
  - `speech_ended_ms`：用户结束说话（松开按键或点击完成）的 Unix 毫秒时间戳。
- 键盘输入或鼠标点击触发的命令不带 `voice`。
- `message` 保持用户识别出的原话，客户端不在文本前拼接任何语音前缀标记。
- **音频不经 `/v1/connect` 传输**：语音音频已在 `/v1/asr` 连接上传输，`/v1/connect` 仅通过 `recognition_id` 关联该次识别。
- 未提交给 Agent 的识别结果（录音过短、无人声、用户取消、识别失败、或仅落入输入框未发送）不发送任何命令。

## 6. 回答（`ask` / `answer`）与控制（`abort` / `pause` / `resume`）

任务执行期间的用户交互分为两类，均通过 `rpc` 命令通道发送，不经设备 `data` 通道：

| 类别 | 场景 | 协议交互 |
|---|---|---|
| **回答** | Agent 在高风险步骤请求确认、需要用户接手，或给出候选项让用户选择 | 服务端下发带 `id` 的 `ask` 事件；客户端回发带相同 `id` 的 `answer` 命令 |
| **控制** | 用户主动停止任务、让 Agent 暂时停手（例如开始说话时）或恢复继续 | 客户端分别发送 `abort`、`pause`、`resume` 命令 |

要点：

- **确认与接手统一使用 `ask(kind="confirm")`**：`title` 标明类别（例如确认或接手），`message` 说明原因及需要用户完成的动作，`confirmLabel` 与 `cancelLabel` 可指定按钮文案。面板仅对 `confirm` 类型的提问识别语音「确认」/「停止」。
- **提问编号必填**：`ask` 与 `ask_dismissed` 的 `id` 均不能为空串，客户端回答时原样带回对应 `id`。
- **提问作废通知**：当提问超时、任务终止或已在其他位置处理时，服务端下发 `ask_dismissed(id)` 通知客户端收起卡片；客户端主动发送 `abort` 后可直接本地收起，无需等待 `ask_dismissed`。
- **回答仅表达用户选择**：对 `confirm` 回答 `confirmed: false` 后，任务是否终止由服务端决定，客户端无需再补发一条 `abort`。
- **停止只需发送一条 `abort`**：服务端负责终止当前任务执行并作废未回答的提问。
- **设备 `data` 通道职责单一**：`data` 帧只承载服务端发起的设备方法调用（`call`）及客户端结果回执（`reply`），客户端不在 `data` 通道发送控制事件。
- **`hud` 仅表示界面状态**：设备调用 `hud` 中 `mode: "waiting_user"` 只用于界面状态展示，具体提问内容与按钮始终由独立的 `ask` 事件下发。
