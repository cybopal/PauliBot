# 云端语音识别接口（`/v1/asr`）

> **状态：已实现（2026-11-13）。** 客户端实现见 `client/Sources/paulibot/CloudRecognizer.swift` 的 `AsrProtocol`；消息 Schema 见 `protocol/asr.schema.json`。
> 这篇只讲线上的通信协议与状态机，接口里不暴露任何后端识别引擎或模型信息。

一句话：客户端开一条 WebSocket，边说边发音频，服务端边听边回文字，说完回最终文字。**一条连接识别一句话。**

## 1. 设计依据

接口是照着专门做流式识别的服务定的（Deepgram、Speechmatics、AssemblyAI、Soniox、ElevenLabs、阿里云百炼、阿里云 NLS、腾讯云、百度）。这些服务在骨架上基本一致，我们照这个骨架：

- 控制消息是 JSON 文本帧，用 `type` 区分；音频是二进制帧。
- 中间结果整段替换，不追加。
- 结束分两步：客户端说「发完了」，服务端出完结果再关连接。
- 出错先发一条 JSON 错误，再关连接。

各家不一致的地方，取法和理由在第 9 节。没有参考的：WebRTC 和全双工的语音对话接口（包括 OpenAI Realtime 那套事件）。

和各家都不一样的两处，是我们自己的要求：

- **没有模型参数**。用哪个引擎、哪个模型由服务端定，请求里不能选，回应和错误里也不带。
- **允许比实时快地发音频**。客户端确认有人声之前只缓存不上传，确认之后要把缓存的一次补发。

## 2. 连接

```
GET wss://<域名>/v1/asr
Authorization: Bearer <JWT>
```

- **token**：和 `/v1/connect` 用的是同一种，登录后向 Hydra 换来的 JWT（5 分钟有效）。每次连接前取一个没过期的。
- **服务端按用户路由并转发语音识别请求**：对客户端而言直接连接 `wss://<域名>/v1/asr`，握手被拒的状态码、`Retry-After`、`X-Request-Id`、每条消息与关闭码均保持一致。账号没有开通时在入口直接返回 HTTP 403。
- **只在握手时验一次**。连接建立之后 token 过期不影响这条连接；连接能开多久由第 7 节的上限管。
- 没有 URL 参数，没有子协议。配置都在第一条消息里。
- 握手到了识别服务的（成功，和它自己拒掉的 429、503）回应里带响应头 `X-Request-Id`，反馈问题时用它在服务端查日志。在它前面就被拒掉的没有这个头：入口上身份不对的 401、账号没开通的 403，握手头不像样的 400，识别服务连不上时的 503。

握手被拒绝时是普通的 HTTP 回应。**只看状态码就能区分**，不需要读响应体（系统的 WebSocket 接口读不到响应体）：

| 状态码 | 意思 | 客户端怎么办 |
|---|---|---|
| 401 | 没带 token、token 不对或过期 | 换一个新 token 再试一次；还是 401 就让用户重新登录 |
| 403 | 登录了，但这个账号没有开通 | 提示找管理员，不重试 |
| 429 | 这个账号同时开的连接太多 | 按 `Retry-After`（秒）等一会儿再试 |
| 503 | 识别服务暂时用不了 | 按 `Retry-After` 等一会儿再试 |

## 3. 一次识别的过程

```
客户端                                  服务端
  │── 握手（带 JWT）───────────────────▶│
  │◀─────────────────────── 101 ───────│
  │── start ──────────────────────────▶│
  │── 音频（二进制帧）─────────────────▶│   不用等 started 就可以发
  │◀──────────────────────── started ──│
  │── 音频 ───────────────────────────▶│
  │◀──────────────────────── partial ──│   打开了中间结果才有
  │── 音频 ───────────────────────────▶│
  │◀──────────────────────── partial ──│
  │── end ────────────────────────────▶│
  │◀────────────────────────── final ──│
  │◀──────────────── 关闭（1000）───────│
```

规则：

1. 连上之后客户端的第一帧必须是 `start`，要在 10 秒内发出。
2. 发完 `start` 可以马上发音频，不用等 `started`。
3. 发了 `end` 之后，服务端**一定**回一条 `final` 或一条 `error`，然后关连接。
4. 出错随时可能发生：服务端发 `error`，然后关连接。一条连接里 `error` 最多一条，发了就结束。
5. **取消**没有专门的消息：客户端直接关连接，服务端丢掉这次识别，不回结果。
6. 要再识别一句，开一条新连接。

## 4. 客户端发的消息

文本帧都是一个 UTF-8 的 JSON 对象，必须有 `type`。服务端对客户端发来的内容是严格的：不认识的 `type`、不认识的字段、取值不对，都回 `bad_request`。

### 4.1 `start`

```json
{
  "type": "start",
  "audio": { "encoding": "pcm_s16le", "sample_rate": 16000, "channels": 1 },
  "language_hints": ["zh", "en"],
  "partials": true,
  "keyterms": ["PauliBot", "Pauli"]
}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `audio.encoding` | 是 | 这一版只收 `pcm_s16le`（16 位有符号、小端、不带文件头） |
| `audio.sample_rate` | 是 | 这一版只收 `16000` |
| `audio.channels` | 是 | 这一版只收 `1` |
| `language_hints` | 否 | 可能说的语言，BCP 47 的写法（`zh`、`en`、`zh-CN`），最多 8 个。是提示，不是限制；不给就是自动判断 |
| `partials` | 否 | 要不要中间结果，默认 `false`。界面上不显示就别开：关着时服务端可以用更准的方式识别 |
| `keyterms` | 否 | 希望优先认出来的词（人名、产品名、术语）。最多 100 个，每个 1–64 个字符。尽力而为，不保证生效 |

音频格式虽然只有一种取值，仍然要写明：以后加别的格式时不会有歧义。

不在这里的东西：模型（服务端定）、标点和数字的写法（服务端统一处理：加标点、数字写成阿拉伯数字、去掉「呃」「嗯」）、断句的参数（没有服务端断句，见 4.3）、用户是谁（看 token）。

### 4.2 音频（二进制帧）

- 内容就是 PCM 采样，按 `start` 里说的格式，不带任何封装。
- 帧怎么切没有含义，服务端按字节流接起来。每帧必须是整数个采样（字节数是偶数），不超过 `max_frame_bytes`。
- 建议每帧 100–200 毫秒的音频（3200–6400 字节）。
- 不限速：可以比实时快（补发缓存的音频）。总量受 `max_audio_ms` 限制。
- 空的二进制帧会被忽略。`start` 之前的二进制帧算出错（`bad_request`）；`end` 之后的会被忽略。

### 4.3 `end`

```json
{ "type": "end" }
```

说完了。服务端把还没处理完的音频处理完，回 `final`。

**一句话什么时候结束由客户端决定**（按键松开、点了完成）。服务端不做断句：中间停顿多久都不会自己结束。

一个字节的音频都没发就 `end`：服务端直接回文字为空的 `final`。

### 4.4 `keepalive`

```json
{ "type": "keepalive" }
```

没有音频可发、又想让连接留着的时候用（比如按下了键、还没开口）。服务端不回应。

超过 `idle_timeout_ms` 既没有音频也没有 `keepalive`，服务端按 `timeout` 断开。音频在持续发的时候不需要它；没有音频时每 5 秒发一次就够。

## 5. 服务端发的消息

客户端对服务端发来的内容要宽松：**不认识的 `type` 忽略，不认识的字段忽略**。这样服务端以后加东西不会把旧客户端弄坏。

### 5.1 `started`

```json
{
  "type": "started",
  "id": "asr_7f3a9c2e41d8",
  "partials": true,
  "keyterms": 2,
  "limits": {
    "max_audio_ms": 300000,
    "max_session_ms": 600000,
    "idle_timeout_ms": 30000,
    "max_frame_bytes": 65536
  }
}
```

| 字段 | 说明 |
|---|---|
| `id` | 这次识别的编号，和握手回应里的 `X-Request-Id` 是同一个 |
| `partials` | 实际会不会发中间结果。请求了也可能是 `false`（当前的识别方式不出中间结果），界面据此决定显示「正在听」还是实时的字 |
| `keyterms` | 实际用上了几个词 |
| `limits` | 这条连接的上限，见第 7 节。客户端以这里的数为准，不要写死 |

`start` 通过检查就发，不等音频。

### 5.2 `partial`

```json
{ "type": "partial", "text": "打开计算器算二十三乘" }
```

- `text` 是**到现在为止整段话**的文字。收到就整个替换掉上一条，不要拼接。
- 后一条可能改掉前一条里已经出现过的字，也可能比前一条短。
- 文字有变化才发。
- 只用来显示。最终结果只看 `final`，不保证 `final` 以最后一条 `partial` 开头。

### 5.3 `final`

```json
{ "type": "final", "text": "打开计算器，算 23 乘 17。", "audio_ms": 4180 }
```

| 字段 | 说明 |
|---|---|
| `text` | 最终文字，已经加好标点。可以是空串：没认出任何内容 |
| `audio_ms` | 服务端这次一共收到多少毫秒的音频。客户端可以和自己发出去的量对一下，对不上说明路上丢了 |

只在 `end` 之后发，一条连接最多一条。发完服务端用 1000 正常关闭。客户端收到 `final` 就算拿到结果了，不用等关闭完成。

### 5.4 `error`

```json
{ "type": "error", "code": "unavailable", "retryable": true, "retry_after_ms": 1000 }
```

| 字段 | 说明 |
|---|---|
| `code` | 固定的代码，见第 6 节 |
| `retryable` | 换一条连接重来有没有可能成功 |
| `retry_after_ms` | 可选：建议等多久再重来 |
| `param` | 可选，只在 `bad_request` 时有：哪个字段不对，例如 `audio.sample_rate` |

错误里没有自由文字，原因只记在服务端的日志里。

## 6. 错误和关闭

| `code` | 什么时候 | 能重试 | 关闭码 |
|---|---|---|---|
| `bad_request` | `start` 不对、消息顺序不对、不是 JSON、帧太大或字节数是奇数 | 否 | 4400 |
| `audio_too_long` | 音频超过 `max_audio_ms` | 否 | 4413 |
| `timeout` | 10 秒内没发 `start`；超过 `idle_timeout_ms` 没有动静；连接超过 `max_session_ms` | 否 | 4408 |
| `rate_limited` | 这个账号用得太频繁 | 是 | 4429 |
| `unavailable` | 识别服务暂时用不了或太忙 | 是 | 4503 |
| `failed` | 这次识别出错了 | 是 | 4500 |

- **关闭码是 4000 加上对应的 HTTP 状态码**，好记，也落在 WebSocket 留给应用自己用的范围里。
- **以 `error` 消息为准**，关闭码是备用：万一消息没收到，还能从关闭码知道原因。
- 遇到不认识的 `code`，按 `retryable` 处理。
- 其他会见到的关闭码：`1000` 正常结束（`final` 之后）；`1001` 服务端在重启，可以重试；`1006` 连接断了、没有收到关闭帧，按网络问题处理，可以重试。

**怎么重试**：开一条新连接，重新发 `start`，音频从头发。所以客户端在拿到 `final` 之前要留着这一句的全部音频。建议最多试 3 次，每次多等一会儿。

## 7. 上限

服务端可以调，客户端以 `started.limits` 里的数为准。

| 名字 | 默认 | 说明 |
|---|---|---|
| `max_audio_ms` | 300000（5 分钟） | 一次识别最多收多少音频 |
| `max_session_ms` | 600000（10 分钟） | 一条连接最长开多久 |
| `idle_timeout_ms` | 30000 | 多久没有音频也没有 `keepalive` 就断开 |
| `max_frame_bytes` | 65536 | 一个二进制帧最大多少字节（2 秒的音频） |

不在 `limits` 里的固定规则：

- 连上之后 10 秒内要发 `start`。
- 文本帧不超过 64 KB。
- 每个账号同时最多 2 条连接，超了握手回 429。
- `end` 之后，服务端最迟在「10 秒加音频时长的 30%」之内回 `final` 或 `error`。客户端可以按同样的时间自己计时兜底。

## 8. 例子

**正常的一句**（打开了中间结果）：

```
→ {"type":"start","audio":{"encoding":"pcm_s16le","sample_rate":16000,"channels":1},"partials":true}
→ <二进制 6400 字节> × 3          确认人声之前缓存的，一次补发
← {"type":"started","id":"asr_7f3a9c2e41d8","partials":true,"keyterms":0,"limits":{…}}
→ <二进制 6400 字节>
← {"type":"partial","text":"打开"}
→ <二进制 6400 字节> …
← {"type":"partial","text":"打开计算器算二十三"}
→ {"type":"end"}
← {"type":"final","text":"打开计算器，算 23 乘 17。","audio_ms":4180}
← 关闭 1000
```

**按了键但没说话**：

```
→ {"type":"start", …}
← {"type":"started", …}
→ {"type":"keepalive"}              每 5 秒一次
→ 关闭                              用户松开了键：直接关，没有结果
```

**服务端太忙**：

```
→ {"type":"start", …}
→ <二进制> …
← {"type":"error","code":"unavailable","retryable":true,"retry_after_ms":1000}
← 关闭 4503
                                    等 1 秒，开新连接，start 和音频从头发
```

**客户端写错了**：

```
→ {"type":"start","audio":{"encoding":"pcm_s16le","sample_rate":44100,"channels":1}}
← {"type":"error","code":"bad_request","retryable":false,"param":"audio.sample_rate"}
← 关闭 4400
```

## 9. 各家不一致的地方，我们怎么取

各家的情况是 2026-11-13 从官方文档整理的，具体的数字以文档为准。

| 问题 | 各家的做法 | 我们的取法和理由 |
|---|---|---|
| 凭据怎么带 | 握手的请求头：Deepgram、Speechmatics、Soniox、百炼。URL 签名：讯飞、腾讯、AWS。URL 里的短期 token：AssemblyAI、ElevenLabs、NLS（给浏览器用，浏览器设不了请求头） | 请求头。我们是原生客户端，token 不该出现在 URL 和访问日志里 |
| 配置放哪 | URL 参数：Deepgram、AssemblyAI、ElevenLabs、腾讯。第一条消息：Speechmatics、Soniox、百炼、NLS、百度 | 第一条消息。词表可能很长，也不该进访问日志；参数不对可以明确报错（AssemblyAI 的 URL 参数拼错了会被悄悄忽略） |
| 发配置后要不要等确认 | 要等：百炼（`task-started`）、NLS（`TranscriptionStarted`）。不用等：Deepgram、Soniox（根本没有确认消息） | 有确认消息（带上限、实际生效的配置），但不用等它，省一次往返 |
| 音频怎么传 | 二进制帧：Deepgram、AssemblyAI、Speechmatics、Soniox、百炼、NLS、腾讯、百度。JSON 里放 base64：ElevenLabs、讯飞听写。自定义封装：火山、AWS | 二进制帧。少三分之一的流量，不用解析 |
| 中间结果 | 整段或整句替换：多数。按词给、带「是否定稿」：Soniox。按序号范围替换：讯飞 | 整段替换。客户端最简单，各种引擎的出字方式都能在服务端换算成它 |
| 谁决定一句话结束 | 服务端断句为主：Deepgram、AssemblyAI、AWS、百炼、百度。客户端决定：ElevenLabs 和 Soniox（默认）、Speechmatics（默认不自动断句）、腾讯（`needvad=0`） | 客户端决定。客户端本来就自己判断人声、由用户按键结束 |
| 结束时最终结果保不保证 | 保证：Speechmatics（`EndOfStream` → `EndOfTranscript`）、AssemblyAI（`Terminate` → `Termination`）、Soniox（`finished: true`）。不保证：Deepgram 的 `Finalize` | 保证：`end` 之后一定有 `final` 或 `error` |
| 取消 | 只有百度有专门的 `CANCEL`，其余都是直接断开 | 直接断开 |
| 出错怎么下发 | JSON 消息再关连接，关闭码对应：AssemblyAI、Speechmatics。只有关闭码：Deepgram。出错不断开：OpenAI | JSON 消息再关连接。关闭码最多带 123 个字节，不够用；出错后还留着连接，状态难说清 |
| 保活 | 应用层的消息：Deepgram（`KeepAlive`）、Soniox（`keepalive`）、百度（`HEARTBEAT`）。WebSocket 自带的 ping：Speechmatics。发静音：AWS、百炼 | 应用层的消息。多数这么做；日志里看得见；以后有浏览器客户端也能用（浏览器发不了 ping） |
| 发送速度 | 要求接近实时：Deepgram（1.25 倍）、腾讯（3 倍）。可以发得快、但只按约 1.25 倍处理：AssemblyAI（积压超过 5 分钟才断） | 不限速，只限总量。原因见第 1 节 |
| 一条连接能不能接着做下一次 | 结束就关：国内多数、Speechmatics、AssemblyAI、Deepgram（它们一条连接里可以有很多句，但那是服务端断出来的连续识别，发了结束就关）。结束后可以复用：百炼 | 结束就关，一条连接一句。状态最简单，每次识别都验一次新的 token |

各家对应的消息名（读他们的文档时对照用）：

| 我们的 | Deepgram | Speechmatics | AssemblyAI | Soniox | ElevenLabs | 百炼 | 腾讯 | 百度 |
|---|---|---|---|---|---|---|---|---|
| `start` | URL 参数 | `StartRecognition` | URL 参数 | 第一条 JSON | URL 参数 | `run-task` | URL 参数 | `START` |
| `started` | 无 | `RecognitionStarted` | `Begin` | 无 | `session_started` | `task-started` | 握手后的 `code:0` | 无 |
| `partial` | `Results`（`is_final:false`） | `AddPartialTranscript` | `Turn`（`end_of_turn:false`） | 未定稿的词 | `partial_transcript` | `result-generated` | `slice_type:1` | `MID_TEXT` |
| `end` | `CloseStream` | `EndOfStream` | `Terminate` | 空的文本帧 | 带 `commit:true` 的音频包 | `finish-task` | `{"type":"end"}` | `FINISH` |
| `final` | `Results`（`is_final:true`）加 `Metadata` | `AddTranscript` 加 `EndOfTranscript` | `Turn`（`end_of_turn:true`）加 `Termination` | 定稿的词加 `finished:true` | `committed_transcript` | `result-generated`（`sentence_end`）加 `task-finished` | `slice_type:2` 加 `final:1` | `FIN_TEXT` |
| `error` | 关闭码 | `Error` | `Error` | 带 `error_code` 的 JSON | 带 `error` 的 JSON | `task-failed` | `code` 非 0 | `FIN_TEXT` 带 `err_no` |
| `keepalive` | `KeepAlive` | WebSocket ping | `KeepAlive` | `keepalive` | 无 | 发静音 | 无 | `HEARTBEAT` |

## 10. 以后怎么改

接口的版本在路径里（`/v1`）。下面这些改动不算改版本，随时可以加：

- 服务端的消息里加新字段、加新的 `type`、加新的错误代码（客户端都会忽略或按 `retryable` 处理）。
- `start` 里加新的可选字段，已有字段接受更多的取值。因为服务端对不认识的字段会报错，所以**先升级服务端，再发用到新字段的客户端**。

改掉已有字段的意思、去掉字段、改消息的顺序，就要换成 `/v2`。

这一版故意没做、以后可以按上面的办法加的：

- 别的音频格式（比如 Opus，省流量）。
- 词的时间和把握程度（`final` 里加可选字段）。
- 服务端断句、一条连接识别多句（各家的做法是加一条「现在出最终结果但不结束」的消息：Deepgram 的 `Finalize`、Speechmatics 的 `ForceEndOfUtterance`、Soniox 的 `finalize`）。
- 给浏览器用的短期 token（放在 URL 里）。
