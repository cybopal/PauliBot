# PauliBot Client–Cloud Wire Protocol

[← Back to PauliBot Overview](../README.md) · English | [简体中文](README.zh-CN.md)

Every public message exchanged between the PauliBot client (macOS) and the cloud server is defined here using **JSON Schema (Draft 2020-12)**.

This protocol defines the **agent session and device capability boundary**: the client submits user input and exposes controlled screen-observation, UI action, command, and file capabilities, while the server returns execution progress, UI notices, and prompts. The protocol intentionally excludes model names, token usage, raw reasoning traces, and server-internal implementation details.

## Three Communication Channels

| Channel | Responsibility | Protocol Definition |
|---|---|---|
| Account & Authentication | Email/password sign-in for a session, exchanged for a short-lived JWT (endpoints advertised by server `/v1/auth-config`) | Standard OAuth 2.0 / OIDC + account session flow; client implementation in `client/Sources/paulibot/Auth.swift` |
| `wss://<host>/v1/connect` | Agent session, commands, events, and device capability RPCs | Full specification in [connect-api.md](connect-api.md); schemas in the four `connect.*.schema.json` files |
| `wss://<host>/v1/asr` | Streaming speech recognition (JSON control frames + binary PCM audio frames) | Full specification in [asr-api.md](asr-api.md); schema in [asr.schema.json](asr.schema.json) |

Both WebSocket channels carry credentials during the handshake via `Authorization: Bearer <JWT>` (self-hosted test servers also support a static access token). Missing, invalid, or expired credentials are rejected with HTTP `401`.

## File Index

| File | Description |
|---|---|
| [connect-api.md](connect-api.md) | Complete `/v1/connect` specification (version negotiation and `4005` semantics, frame resumption, command/event boundaries, `voice` metadata, `ask`/`answer`, and control commands) |
| [connect.frames.schema.json](connect.frames.schema.json) | `/v1/connect` outer WebSocket transport frames (`hello`, `ready`, `resumed`, `error`, `ack`, `rpc`, `open`, `data`, `close`, `exit`, `bye`) |
| [connect.commands.schema.json](connect.commands.schema.json) | `/v1/connect` client-to-cloud `rpc` commands |
| [connect.events.schema.json](connect.events.schema.json) | `/v1/connect` cloud-to-client `rpc` events |
| [connect.device.schema.json](connect.device.schema.json) | `/v1/connect` device capability calls and receipts (`data` frame payloads) |
| [asr-api.md](asr-api.md) | Complete `/v1/asr` specification (handshake, state machine, binary audio frames, rate/size limits, error codes, and retries) |
| [asr.schema.json](asr.schema.json) | `/v1/asr` JSON text control frame schema |

## JSON Schema Conventions

- Each schema file's top-level `oneOf` lists every message type it defines, with individual definitions under `$defs`.
- **Strict validation by default:** Custom protocol messages declare `additionalProperties: false`, rejecting unknown fields. Two exceptions apply:
  - `result_observe` (screen observation payload): large and frequently evolving, currently constraining top-level and core fields only.
  - `/v1/asr` server-to-client messages: clients ignore unknown fields and unknown `type` values for backward-compatible server upgrades.
- Every message definition includes `examples` (must pass validation); key security and boundary invariants include `x-invalid` (must fail validation).
- `x-from` marks message direction (`client`, `cloud`, or `both`) when a single file contains bidirectional messages.
- `x-status: draft` marks draft definitions not yet live in production (no draft entries are currently present).
- Device RPC reply payloads (`reply.result`) vary by method name; each method's result structure is defined under `result_<method>`.

## Client Protocol Verification

After building the client release binary, run the standalone protocol conformance test (zero external dependencies, no server required):

```bash
node --test tests/helper-wire-schema.test.mjs
```

This test exercises real client code paths (`paulibot wire-samples`), validates every emitted command against `connect.commands.schema.json`, and checks that all command types constructed in the Swift client source are defined in the schema.

Notes:

- Device results that require live macOS Accessibility and Screen Recording permissions (`result_observe`, `result_act`, `result_shot`, etc.) are not sampled live in headless automated tests.
- Command names for `get_state`, `pause`, and `resume` are covered by source scanning, and voice pause/resume state transitions are verified by `paulibot selfcheck`.
