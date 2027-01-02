## Project context and checks

- Use [the project handoff](../docs/HANDOFF.md) and [open requirements](../docs/OPEN-REQUIREMENTS.md) for current behavior and pending owner checks. The sync engine is Windows PowerShell 5.1 under `scripts/`. The Tauri desktop app lives under `gui/` and calls the engine through `scripts/Invoke-GuiAction.ps1`.
- Choose checks for the layers touched. Run `powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1` for the engine, `node --test` from the repo root for JavaScript, and `cargo test --manifest-path gui/src-tauri/Cargo.toml` for Rust.
- For changes to the Home page, also run `node tests/browser/run.mjs`: headless Edge on fake data, two and a half to three minutes. `node tests/browser/preview.mjs` serves the page on its own, for a look.
- Use test fixtures or local test folders for development checks. Keep credentials, recovery keys, and private config out of task specs and reports. Live sync, migration, and deletion checks against the owner's PikPak account require explicit authorization.
