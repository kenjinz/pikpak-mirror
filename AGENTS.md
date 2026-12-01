# PikPak Sync project instructions

## Feature work in Orca

Use Orca supervised orchestration for feature implementation. The session that receives the feature request coordinates the run, checks each handoff, and reports the outcome. If Orca gives you Task and Dispatch IDs, follow that assignment and report through Orca. The coordinator owns dispatch and sequencing for the feature.

| Role | Eligible models and Orca launch flags | Responsibility |
| --- | --- | --- |
| Planning and review | Claude Opus (`--agent claude --model claude-opus-5-5`) | Plan the feature and independently review the implementation against the plan, user requirements, and verification evidence. |
| Implementation | GPT-Sol (`--agent codex --model gpt-6.2-sol`) | Implement the plan, edit relevant code and tests, and fix review findings. |
| Research and execution | GPT-Luna (`--agent codex --model gpt-6-luna`) or Claude Haiku (`--agent claude --model claude-haiku-5-5`) | Research the repository and external sources, use tools, run commands and checks, and collect evidence for the other roles. |

Assign implementation to GPT-Sol and keep one implementation owner per feature. Delegate research, shell commands, external tool calls, builds, and test execution to Luna or Haiku. Use both when they have independent assignments. The coordinator uses Orca commands to manage the run, and each worker uses the editing tools needed for its assigned deliverable. If the host or account cannot launch any eligible model for a role, report the blocker and ask before using a model outside that role.

## Run the feature

1. **Research with Luna or Haiku.** Gather the relevant code paths, existing behavior, constraints, and candidate verification commands. Include file references, sources, and any baseline failures that matter to the request.
2. **Plan with Opus.** Give Opus the user request and research findings. Get a plan with acceptance criteria, expected file changes, edge cases, and verification steps. Resolve any material scope decisions before handing the plan to the implementer.
3. **Implement with Sol.** Give the implementer the plan and research. The implementer owns feature edits and returns the changed files, implementation notes, and any deviations. Route command requests to Luna or Haiku in the feature worktree.
4. **Verify with Luna or Haiku.** Run the relevant checks against the implementation. Return the worktree and revision or diff tested, exact commands, exit codes, and failure details. Send regressions to the implementer and rerun affected checks after fixes.
5. **Review with Opus.** Send the actual diff, plan, and verification results to Opus. Ask for an approval or findings with file references and severity. Route fixes to the implementer, rerun checks through Luna or Haiku, and return the updated diff to Opus. Report completion after the latest changes pass the applicable checks and Opus approves. Report any unresolved blocker or verification gap with the outcome.

## Orca handoffs

- Load the guide with `orca skills get orchestration`, using the executable identified by `ORCA_CLI_COMMAND` when set. Follow the installed guide for dispatch, recovery, and worker reports. Use `orca orchestration`, including `worker-start` and `send`, for these roles.
- Start a local worker with `orca orchestration worker-start --environment local --worktree current --agent <agent> --model <model-id> --spec-file <path>`. Use the flags from the role table. Include the user goal, role, input artifacts, allowed edits, exact target worktree, and expected evidence in each task spec.
- Use the current feature worktree when it is safe to share. If isolation is needed, use Orca to create the feature worktree and give implementation, verification, and review the same target. Keep one writer for the feature files. Give verification and review the exact changes the implementer produced, including uncommitted files where relevant.
- Use `orca orchestration send --to dispatch:<dispatch_id> --subject <topic> --body-file <path>` for follow-ups. Follow Orca's receipts and resume on its wake messages. Read each result before starting a phase that depends on it, since `worker_done` reports completion of the assignment and can include failed checks or review findings.

## Project context and checks

- Use [the project handoff](docs/HANDOFF.md) and [open requirements](docs/OPEN-REQUIREMENTS.md) for current behavior and pending owner checks. The sync engine is Windows PowerShell 5.1 under `scripts/`. The Tauri desktop app lives under `gui/` and calls the engine through `scripts/Invoke-GuiAction.ps1`.
- Choose checks for the layers touched. Run `powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1` for the engine, `node --test` from the repo root for JavaScript, and `cargo test --manifest-path gui/src-tauri/Cargo.toml` for Rust.
- Use test fixtures or local test folders for development checks. Keep credentials, recovery keys, and private config out of task specs and reports. Live sync, migration, and deletion checks against the owner's PikPak account require explicit authorization.
