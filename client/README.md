# PauliBot macOS Client

[← Back to PauliBot Overview](../README.md) · English | [简体中文](README.zh-CN.md)

The native macOS desktop client for **PauliBot**, written in pure Swift with zero third-party runtime requirements on the user's Mac (no Node.js or Python installation required to run the app). It combines the floating control panel, voice input with embedded WebRTC VAD (`CFVAD`), macOS Accessibility / Screen Recording observation, desktop action execution, and an in-process session link into a single binary (`paulibot`).

## Directory Layout

```text
client/
├── Package.swift               # SwiftPM manifest (package: PauliBot)
├── Sources/
│   ├── paulibot/               # Swift application, device link, auth, voice, accessibility
│   │   └── Resources/          # Standard macOS .lproj localization tables (en, zh-Hans)
│   ├── CL10nFallback/          # Embedded English localization fallback
│   └── CFVAD/                  # Vendored WebRTC libfvad (BSD-3-Clause)
├── packaging/
│   └── PauliBot.entitlements.plist
└── scripts/
    └── make-icon.swift
```

## Requirements

- **macOS 14 (Sonoma) or later** (Apple Silicon or Intel)
- **Swift 6.2 or later** (Xcode 26+ / Swift 6.2+ toolchain)
- **Python 3** (used by `bin/build-app` for post-build packaged binary verification)
- **Node.js 22+** (only needed to run the standalone verification tests under `tests/`)

## Building & Packaging

Run the commands below from the repository root:

### 1. Build the release binary

```bash
(cd client && swift build -c release)
```

### 2. Package a macOS `.app` bundle

```bash
bin/build-app
```

By default, `bin/build-app` produces a **`customPackaged`** bundle (`dist/PauliBot Custom.app`, bundle ID `com.cybopal.paulibot.custom`, config directory `~/.paulibot-custom`) targeting the international edition (`--edition intl`; pass `--edition cn` for the CN edition).

PauliBot strictly isolates three compile-time build modes (see [SECURITY.md](../SECURITY.md) for the full threat model and signing guidance):

| Build Mode | Command | Bundle ID & App | Config Directory | Server Configuration |
|---|---|---|---|---|
| **Custom Packaged** (`customPackaged`, default) | `bin/build-app` | `com.cybopal.paulibot.custom` / `PauliBot Custom.app` (supports `--bundle-id` & `--app-name`) | `~/.paulibot-custom` | Official Cloud or custom server in **Settings › Server** |
| **Official Locked** (`officialLocked`) | `bin/build-app --lock-official-cloud` | `com.cybopal.paulibot` / `PauliBot.app` | `~/.paulibot` | Locked to packaged edition's official cloud; ignores `server.json` & dev env vars |
| **Dev Local Control** (`devLocalControl`) | `bin/build-app --enable-local-control` (unsigned local dev only) | `com.cybopal.paulibot.dev` / `PauliBot Dev.app` | `~/.paulibot-dev` | Official or custom server; env overrides & local `ctl` enabled |

> **Redistribution & Signing:** Local `bin/build-app` runs without `--sign` use an ad-hoc signature intended only for personal testing on the build machine. Before distributing any build to others, read [SECURITY.md](../SECURITY.md) and sign with your own Apple Developer ID (`--sign`, `--notarize`, `--bundle-id`, `--app-name`).

## Connecting to a Server

- **Official Cloud (Private Beta):** **[Apply for the Private Beta](https://lab.cybopal.com/products/paulibot/apply)** to get a hosted account. Official builds connect to `pauli-bot.cybopal.bot` (`intl`, default) or `pauli-bot.cybopal.net` (`cn`) over HTTPS/WSS using OAuth 2.0 / OIDC account sign-in.
- **Custom / Self-Hosted Server:** In `customPackaged` or `devLocalControl` builds, open **Settings › Server** and enter your server's domain or IP, port, TLS setting, and authentication mode (account login or static access token).
  - In packaged builds (`officialLocked` and `customPackaged`), non-loopback account sign-in unconditionally enforces **HTTPS/TLS** and strict same-origin `/v1/auth-config`. Only `devLocalControl` allows opting into non-loopback plaintext HTTP account sign-in via `PAULIBOT_ALLOW_INSECURE_DEV_HTTP=1` for local development/testing (see [SECURITY.md](../SECURITY.md)).
  - Connecting to any non-official server displays a persistent non-official indicator and requires an explicit per-launch in-memory confirmation in the panel before connecting or transmitting credentials.
  - To implement a compatible server, see the open wire protocol in [protocol/README.md](../protocol/README.md), [protocol/connect-api.md](../protocol/connect-api.md), and [protocol/asr-api.md](../protocol/asr-api.md).

## Running Standalone Tests

All standalone client tests run locally without touching your screen, requiring macOS Accessibility permissions, or connecting to any cloud server:

```bash
(cd client && swift build -c release)
node tests/run-client-tests.mjs
```

Included suites:
- `tests/helper-selfcheck.test.mjs`: Runs `paulibot selfcheck`, covering `BuildMode` CLI/socket/environment isolation policies, `.lproj` localization loading & live language switching, `ServerConfig` validation, `Auth.checkConfig` origin/HTTPS enforcement, `Edition` & `Apps.isSelf`, voice state machine invariants, and UI safety checks.
- `tests/helper-i18n.test.mjs`: Validates `en.lproj` and `zh-Hans.lproj` `Localizable.strings` syntax (`plutil -lint`), exact key & placeholder parity, and Swift `L(...)` call-site coverage with zero orphan keys.
- `tests/helper-backend-client.test.mjs`: Compiles `BackendClient.swift` directly against a deterministic test harness to verify connection replacement, cancellation, and late-event discarding.
- `tests/helper-wire-schema.test.mjs`: Runs `paulibot wire-samples` and validates every emitted client command against `protocol/connect.commands.schema.json`, plus checks that all command types constructed in Swift source exist in the schema.

**Known Stage 1 test scope:** Live server–client integration tests for `DeviceLink` reconnection replay and `dev_*` remote execution rely on the server runtime and are not yet part of this standalone repository; they will be added alongside the open-source Community Edition agent runtime.

## License

- Licensed under **Apache-2.0** (see [LICENSE](../LICENSE) and [NOTICE](../NOTICE)).
- Embedded WebRTC `libfvad` under `Sources/CFVAD/` is licensed under **BSD-3-Clause** (see [Sources/CFVAD/LICENSE](Sources/CFVAD/LICENSE)).
