# CFVAD: libfvad (WebRTC Voice Activity Detection)

The 12 C files and 9 headers match [libfvad `v1.0-6-gaa3c662`](https://github.com/dpirch/libfvad/tree/aa3c662c9c1291128eb1756b7566c2594d317813), Daniel Pirch's standalone port of WebRTC VAD. Upstream tests and examples are omitted.

- **License:** BSD-3-Clause (The WebRTC project authors & Daniel Pirch). See `LICENSE`, `AUTHORS`, and `PATENTS` in this directory.
- **Usage:** `fvad_new()` -> `fvad_set_mode(_, 2)` (Aggressive) -> `fvad_set_sample_rate(_, 16000)` -> `fvad_process(...)` per 20 ms frame (320 samples).
