<div align="center">

# PauliBot

**Full-duplex omni-modal AI assistant for Computer Use & Robot Use by [CyboPal Lab](https://lab.cybopal.com/)**

**PauliBot lets you control your Mac by voice, much like [OpenAI Skydive](https://openai.com/index/meet-skydive/). It reads interface text and controls first and uses screenshots only when needed to reduce visual token usage.**

[![Apply for Private Beta](https://img.shields.io/badge/Private%20Beta-Apply%20Now-7856a1?style=for-the-badge)](https://lab.cybopal.com/products/paulibot/apply)
[![CyboPal Lab](https://img.shields.io/badge/CyboPal%20Lab-lab.cybopal.com-183047?style=for-the-badge)](https://lab.cybopal.com/)

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-2563eb?logo=apple&logoColor=white)](client/README.md#requirements)
[![Swift 6.2+](https://img.shields.io/badge/Swift-6.2%2B-e65328?logo=swift&logoColor=white)](client/README.md#requirements)
[![Apple Silicon · Intel](https://img.shields.io/badge/CPU-Apple%20Silicon%20%C2%B7%20Intel-455a73)](client/README.md#requirements)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-2d6a4f)](LICENSE)

English | [简体中文](README.zh-CN.md)

</div>

---

## Overview

**PauliBot** (`cybopal/PauliBot`) is an interactive **Computer Use + Robot Use** AI assistant developed by [CyboPal Lab](https://lab.cybopal.com/) ([CyboPal](https://cybopal.com)), designed to combine full-duplex omni-modal interaction with real-world task execution across desktop computers and robotic embodiments.

We are open-sourcing PauliBot **progressively**:

- **Open-Sourced Today:** The native pure-Swift **macOS client** ([`client/`](client/README.md), zero Node.js or Python runtime dependencies on the user's Mac), the public `/v1/connect` and `/v1/asr` wire protocols ([`protocol/`](protocol/README.md)), the standalone packaging & signing toolchain (`bin/build-app`), and zero-dependency client tests (`tests/`).
- **Progressive Rollout:** Full-duplex omni-modal interaction, multi-platform & Robot Use support (**Windows**, **Linux**, **Robot Use**), **PauliBot Agent (Community Edition)**, and an open **Benchmark** in a separate repository — tracked in the [Open-Source Roadmap](#open-source-roadmap).

> Want to try PauliBot right away? **[Apply for the Private Beta →](https://lab.cybopal.com/products/paulibot/apply)**  
> Explore more research and products at **[CyboPal Lab →](https://lab.cybopal.com/)**

---

## Key Features (macOS Client)

- **Non-Intrusive Floating Companion (Pauli)**
  - Lives as a lightweight, draggable companion in the corner of your screen with expressive live state indicators, collapsible step-by-step progress bubbles, and a subtle Metal screen-edge glow while tasks run.
  - Built as a non-activating panel so it never steals keyboard or window focus from the app being operated.
- **Voice-First Interaction**
  - Start voice input anytime via global shortcut (default `⌥C`, supporting push-to-talk or tap-to-toggle) or the inline microphone button.
  - Embedded local audio preprocessing and WebRTC Voice Activity Detection (`CFVAD` / `libfvad`) with live captions, mid-task voice interjection, and hands-free voice confirmation or stop.
- **Native macOS Computer Use Execution**
  - Combines macOS Accessibility observation, on-demand Screen Recording screenshots & OCR, desktop action execution, and an in-process session link inside a single native Swift binary (`paulibot`).
- **Safety Boundaries & Instant User Control**
  - Requests only standard macOS permissions (**Accessibility**, **Screen Recording**, and **Microphone**) with transparent status checks in Settings.
  - Supports human-in-the-loop confirmation and handoff dialogs for sensitive actions (such as payments, logins, CAPTCHAs, permanent deletions, and system security settings).
  - **Stop tasks anytime:** press the global stop shortcut (default `⌥X`), click the red **Stop** button, or right-click Pauli to send an `abort` control signal to the server (and discard any active voice recording).
  - Strictly isolates three compile-time build modes (`customPackaged`, `officialLocked`, and `devLocalControl`) to protect credentials and macOS permissions (see [SECURITY.md](SECURITY.md)).

---

## Side-by-side runs on MacArena

**Skydive** (left) and **PauliBot** (right) follow the same English prompt on the same Mac. Each pair starts at prompt submission and plays at **1×** with all waits intact. Select a preview to watch the full-resolution recording.

| Task | Side‑by‑side&nbsp;comparison | Skydive | PauliBot |
|---|:---:|---:|---:|
| `#40` Reschedule a kickoff meeting | [<img src="assets/macarena/40.webp" width="480" alt="Watch MacArena #40">](https://lab.cybopal.com/play/macarena-40) | 28.93 s | **17.76 s** |
| `#44` Move a shopping reminder | [<img src="assets/macarena/44.webp" width="480" alt="Watch MacArena #44">](https://lab.cybopal.com/play/macarena-44) | **11.23 s** | 13.45 s |

<details>
<summary>Show 3 more comparisons</summary>

| Task | Side‑by‑side&nbsp;comparison | Skydive | PauliBot |
|---|:---:|---:|---:|
| `#49` Save a webpage as a PDF | [<img src="assets/macarena/49.webp" width="480" alt="Watch MacArena #49">](https://lab.cybopal.com/play/macarena-49) | 12.46 s | **7.71 s** |
| `#22` Switch Obsidian to light mode | [<img src="assets/macarena/22.webp" width="480" alt="Watch MacArena #22">](https://lab.cybopal.com/play/macarena-22) | **6.89 s** | 16.21 s |
| `#25` Save a chocolate cake recipe in Notes | [<img src="assets/macarena/25.webp" width="480" alt="Watch MacArena #25">](https://lab.cybopal.com/play/macarena-25) | **10.96 s** | 16.98 s |

The PDF clip shows PauliBot’s fastest of seven attempts.

</details>

Timings cover only these five selected runs and measure elapsed time from prompt submission to task completion. [See the prompts and verification notes](https://lab.cybopal.com/paulibot#macarena).

---

## Architecture

PauliBot is architected around a decoupled **Live Interaction + Async Execution** design: a non-blocking **full-duplex omni-modal live path** handles real-time audio, vision, and interruption, while an **async delegation and execution plane** coordinates long-horizon planning and real-world actions across both **Computer Use** and **Robot Use** adapters. *(Current release scope and rollout status are tracked in the [Open-Source Roadmap](#open-source-roadmap).)*

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/architecture-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="assets/architecture-light.svg" />
  <img alt="PauliBot Architecture" src="assets/architecture-light.svg" width="100%" />
</picture>

### Four Core Paths

1. **Live Path (Direct Full-Duplex Omni-Modal Interaction)**
   - The **User Device** (Computer / Robot) streams real-time audio and visual context directly with the **Interaction Model** over WebRTC for turnless omni-modal dialogue and model-native barge-in, keeping live interaction strictly non-blocking.
2. **Async Delegation (Crossing the Async Boundary)**
   - When an intent requires multi-step execution, tool use, goal revision, or cancellation, the **Interaction Model** emits an asynchronous RPC delegation to the **Interaction Runtime**, isolating real-time interaction from long-horizon reasoning latency.
   - The **Interaction Runtime** and its **Execution Coordinator** own goal versioning, action validation, deduplication, cancel ACKs, and single-owner action commits, orchestrating the async **Task Agent** (long-horizon planning, multi-step tool calls, replanning, and session memory) together with pluggable **Computer Use** and **Robot Use** adapters.
3. **Sideband Update**
   - Verified execution receipts, observations, and task progress flow from the **Interaction Runtime** back into the **Interaction Model** over a sideband channel so the model communicates real-time updates naturally during live interaction.
4. **Local Stop Path**
   - Stop signals route directly from the **User Device** into the **Interaction Runtime** without a cloud model round trip, providing immediate local action cancellation whenever the user intervenes.

---

## Repository Modules & Quick Start

| Module | Description | Documentation |
|---|---|---|
| `client/` | Native macOS pure-Swift desktop client (`paulibot`), voice frontend (`CFVAD`), localization (`.lproj`), and Computer Use execution layer | [client/README.md](client/README.md) |
| `protocol/` | Open client–cloud wire protocol (`/v1/connect` & `/v1/asr`, JSON Schema 2020-12) | [protocol/README.md](protocol/README.md) |
| `bin/build-app` | Standalone macOS `.app` / `.dmg` packaging, verification, and signing script | [client/README.md](client/README.md) · [SECURITY.md](SECURITY.md) |
| `tests/` | Zero-dependency standalone client & protocol verification tests | [client/README.md](client/README.md) |

### Try PauliBot (Hosted Private Beta)

- **[Apply for the Private Beta](https://lab.cybopal.com/products/paulibot/apply)** — signed & notarized macOS 14+ installers for Apple Silicon (`arm64`) and Intel (`x64`).

### Build the macOS Client from Source

Requires **macOS 14+**, **Swift 6.2+** (Xcode 26+ toolchain), **Python 3**, and **Node.js 22+** (for tests):

```bash
(cd client && swift build -c release)   # Build the release binary
node tests/run-client-tests.mjs         # Run standalone client tests
bin/build-app                           # Package dist/PauliBot Custom.app
```

See **[client/README.md](client/README.md)** for full build instructions, three-tier build isolation (`customPackaged` / `officialLocked` / `devLocalControl`), custom server setup, and test suite details.

---

## Open-Source Roadmap

PauliBot is rolling out progressively toward the full architecture above. The checklist below tracks what is included in the current open-source release versus upcoming milestones:

- [x] **macOS Client & Open Wire Protocol (Current Release)**
  - Pure Swift macOS Computer Use client (`client/`), public `/v1/connect` (session commands, events, device RPCs, and server-routed `abort` stop control; see [protocol/connect-api.md](protocol/connect-api.md)) and `/v1/asr` (streaming speech recognition; see [protocol/asr-api.md](protocol/asr-api.md)) wire protocols (`protocol/`), packaging toolchain (`bin/build-app`), and standalone client tests (`tests/`).
- [ ] **Full-Duplex Omni-Modal Interaction**
  - Direct WebRTC full-duplex omni-modal live path with turnless dialogue, model-native barge-in, sideband state updates, and cloud-bypassing local stop path.
- [ ] **Multi-Platform & Robot Use Support**
  - [ ] **Windows**
  - [ ] **Linux**
  - [ ] **Robot Use** execution adapter (skills, policies, and local robot controller integration)
- [ ] **PauliBot Agent (Community Edition)**
  - Open-source self-hosted async Task Agent, Interaction Runtime / Execution Coordinator, and planning loop allowing users to bring their own model and ASR API keys.
- [ ] **Benchmark** *(separate repository)*
  - Reproducible evaluation suite for interactive Computer Use & Robot Use agents.

---

## Explore CyboPal Lab

PauliBot is built by **[CyboPal Lab](https://lab.cybopal.com/)**. Visit our homepage to follow our latest projects, research updates, and product launches:

- **CyboPal Lab:** <https://lab.cybopal.com/>
- **PauliBot Private Beta Application:** <https://lab.cybopal.com/products/paulibot/apply>
- **Privacy Policy:** <https://lab.cybopal.com/products/paulibot/privacy>
- **Terms of Service:** <https://lab.cybopal.com/products/paulibot/terms>
- **Contact:** `lab@cybopal.com`

## Contributing & Security

- Please read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.
- Please read [SECURITY.md](SECURITY.md) for the security model, signing requirements, and vulnerability disclosure process (`lab@cybopal.com`).

## License & Trademarks

- Licensed under the **Apache License, Version 2.0** — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
- Embedded WebRTC `libfvad` under `client/Sources/CFVAD/` is licensed under **BSD-3-Clause** (see [client/Sources/CFVAD/LICENSE](client/Sources/CFVAD/LICENSE)).
- **Trademarks:** "PauliBot", "CyboPal", and the "Pauli" mascot character artwork are trademarks of CyboPal. The Apache-2.0 license does not grant trademark rights; see [NOTICE](NOTICE) for details.
