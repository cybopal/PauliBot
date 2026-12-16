# Contributing to PauliBot

Thank you for your interest in contributing to **PauliBot**!

## Stage 1 Contribution & Sync Model

During Stage 1 of PauliBot's open-source rollout (macOS client + wire protocol), `cybopal/PauliBot` is published as a deterministic one-way mirror from CyboPal's internal mainline while the self-hosted cloud agent runtime is being prepared for Stage 2.

Because of this mirror workflow:
- Direct GitHub UI merges to `main` are disabled by branch protection so mirror syncs never overwrite merged commits.
- **Pull Requests and Issues are warmly welcomed and reviewed publicly on GitHub.**
- Once a Pull Request is approved in public review, a maintainer ports the change into the internal mainline with full `Co-authored-by` credit to the original author, publishes the synced commit back to `cybopal/PauliBot`, and closes the PR with a link to the synced commit.

## Before Opening a Pull Request

Follow the [Google Swift Style Guide](https://google.github.io/swift/) for new Swift files and match the surrounding style in existing files.

1. **Keep changes focused:** Prefer small, well-scoped PRs covering either the macOS client (`client/`), the packaging script (`bin/build-app`), the public protocol (`protocol/`), or standalone tests (`tests/`).
2. **Preserve security boundaries:** Do not relax `BuildMode` isolation, CLI/socket allowlists, kernel `LOCAL_PEERPID` checks, Hardened Runtime entitlements, or custom-server confirmation / HTTPS rules. See [SECURITY.md](SECURITY.md).
3. **Update protocol schemas first:** If a change affects wire messages, update the relevant `protocol/*.schema.json` and specification markdown (`protocol/connect-api.md` or `protocol/asr-api.md`) together with client code and `wire-samples` coverage.
4. **Run local verification:**
   ```bash
   (cd client && swift build -c release)
   node tests/run-client-tests.mjs
   zsh -n bin/build-app
   ```
5. **Check staged files.** After `git add`, run the following command from the repository root with Node.js 22+ and a version of Git that supports `git ls-files --format`.
   ```bash
   node tests/check-large-files.mjs
   ```
   The check scans every tracked file in the Git index. It rejects files larger than 10 MiB and [common archive and installer extensions](tests/check-large-files.mjs). Keep build and packaging artifacts out of version control.

## License

By submitting a contribution to this repository, you agree that your contribution is licensed under the **Apache License, Version 2.0** (see [LICENSE](LICENSE)).
