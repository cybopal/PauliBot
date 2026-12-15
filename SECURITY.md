# Security Policy

## Scope & Threat Model

PauliBot is a macOS desktop automation client that requests **Accessibility**, **Screen Recording**, and **Microphone** permissions to carry out tasks on the user's behalf.

- **Server Trust Boundary:** The device runtime trusts the connected server when executing requested capabilities (`observe`, `act`, `shot`, `dev_exec`, `dev_fs`). Action approval gates and risk policies live on the server. **Only connect PauliBot to a server you fully trust.**
- **What Packaged Hardening Protects Against:** We do not claim to defeat arbitrary same-UID macOS privilege escalation against unsigned files or OS-level attack surfaces. Instead, packaged builds use explicit compile-time and runtime allowlists to close external CLI control surfaces, restrict local Unix socket access, ignore untrusted environment overrides, and strictly isolate official cloud builds from custom-server builds.

## Three-Tier Build Isolation

PauliBot compiles into three physically isolated modes with distinct bundle identifiers, `.app` names, and configuration directories:

| Mode | Bundle ID | Config Directory | External CLI Allowlist | External Local Socket Allowlist (`peerPid != getpid()`) | Environment & `server.json` |
|---|---|---|---|---|---|
| `officialLocked` | `com.cybopal.paulibot` | `~/.paulibot` | `app`, `selfcheck`, `ctl show` | `gui_action(show)` only | Ignores `server.json` and all dev/server env overrides |
| `customPackaged` | `com.cybopal.paulibot.custom` (or custom `--bundle-id`, never official ID) | `~/.paulibot-custom` | `app`, `selfcheck`, `ctl status\|show\|quit\|relaunch` | `gui_status` (minimal `{busy, version}`) and `gui_action(show\|quit\|relaunch)` | Reads `server.json`; ignores all dev/server env overrides |
| `devLocalControl` | `com.cybopal.paulibot.dev` | `~/.paulibot-dev` | Full CLI (unsigned local dev/E2E only; incompatible with `--sign` / `--notarize`) | Full local control | Full env overrides (including explicit `PAULIBOT_ALLOW_INSECURE_DEV_HTTP=1` opt-in for non-loopback HTTP account login) |

### Custom Server Safeguards (`customPackaged`)

- **Strict Same-Origin Auth Config:** `/v1/auth-config` must return `issuer`, `kratos`, and `accounts` on the exact same origin as the configured server.
- **Mandatory HTTPS/TLS for Non-Loopback Account Sign-In:** Account login unconditionally refuses plaintext `http://` on any non-loopback host in `officialLocked` and `customPackaged`. Only `devLocalControl` permits non-loopback plaintext HTTP account sign-in when `PAULIBOT_ALLOW_INSECURE_DEV_HTTP=1` is explicitly set (strict same-origin checks still apply).
- **Per-Launch In-Memory Confirmation:** Connecting to any non-official server (including loopback addresses) requires clicking an explicit in-panel confirmation card on every app launch. Confirmation state is memory-only, never persisted to disk, and cannot be triggered over the external Unix socket.
- **Persistent UI Indicator:** Custom-server sessions display a persistent non-official banner/badge in the panel and menu bar.

## Kernel `LOCAL_PEERPID` & Hardened Runtime Prerequisite

The in-process device client communicates with the panel's local Unix socket (`<config-dir>/helper-<pid>.sock`). On every accepted connection, `SocketServer` queries the macOS kernel via `getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, ...)` (fail-closed if unavailable):

- **`peerPid == getpid()`:** Permitted to execute cloud-dispatched device capabilities (`observe`, `act`, `shot`, etc.).
- **`peerPid != getpid()`:** Restricted strictly to the external socket allowlist above.

**Hardened Runtime is a mandatory security prerequisite for this boundary:** `LOCAL_PEERPID` relies on macOS Hardened Runtime (`codesign --options runtime`) to prevent another same-UID process from injecting code via debuggers or `DYLD_INSERT_LIBRARIES`.

The entitlements file (`client/packaging/PauliBot.entitlements.plist`) intentionally grants only:
- `com.apple.security.device.audio-input`
- `com.apple.security.automation.apple-events`

**Never add** `com.apple.security.get-task-allow`, `com.apple.security.cs.allow-dyld-environment-variables`, `com.apple.security.cs.disable-library-validation`, or `com.apple.security.cs.allow-jit` to distributed builds.

## Ad-Hoc Signing & macOS TCC Warning

Running `bin/build-app` locally without `--sign` produces an **ad-hoc signed** `PauliBot Custom.app` with a designated requirement matching bundle identifier only (`identifier "com.cybopal.paulibot.custom"`).

- This allows you to rebuild locally during development without re-granting Accessibility / Screen Recording permissions every time.
- **Weakened Local Socket Isolation (No Hardened Runtime):** Ad-hoc signed builds do **not** enable macOS Hardened Runtime (`codesign --options runtime`), so same-UID processes are not prevented from attaching a debugger or injecting code. Consequently, `LOCAL_PEERPID` local-socket isolation is weakened on ad-hoc builds and only reaches full strength on Developer ID builds signed with Hardened Runtime.
- **TCC Permission Inheritance Risk:** Because an ad-hoc requirement has no Apple Team ID anchor, any other ad-hoc signed executable on the same Mac using the same bundle identifier could inherit those TCC permissions.
- **Mandatory Practice for Distribution:** Never distribute ad-hoc signed builds to other users. For any redistribution, sign with your own Apple Developer ID Application certificate (`--sign`), enable Hardened Runtime and Apple notarization (`--notarize`), and assign your own `--bundle-id` and `--app-name` (do not reuse `com.cybopal.paulibot`).

## Reporting a Vulnerability

If you discover a security vulnerability in PauliBot, please report it privately rather than opening a public GitHub issue:

- **Email:** `lab@cybopal.com`
- **Please include:** A clear description of the issue, affected build mode and version, reproduction steps, and potential impact.

We will acknowledge receipt promptly and coordinate remediation and disclosure with you.
