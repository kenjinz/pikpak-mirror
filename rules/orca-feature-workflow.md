## Feature work in Orca

Use Orca supervised orchestration for feature implementation. The session that receives the feature request coordinates the run, checks each handoff, and reports the outcome. If Orca gives you Task and Dispatch IDs, follow that assignment and report through Orca. The coordinator owns dispatch and sequencing for the feature.

| Role | Eligible models and Orca launch flags | Responsibility |
| --- | --- | --- |
| Planning | Claude Opus (`--agent claude --model claude-opus-5-5 --effort medium`) | Turn the user request and research findings into a plan with acceptance criteria. |
| Implementation review | Claude Opus (`--agent claude --model claude-opus-5-5 --effort high`) | Independently check whether the implementation satisfies each user requirement and acceptance criterion. |
| Implementation | Claude Sonnet (`--agent claude --model <sonnet-model-id>`) or GPT-Sol (`--agent codex --model gpt-6.2-sol`) | Implement the plan and fix findings in the application code. |
| Test writing | GPT-Sol (`--agent codex --model gpt-6.2-sol --effort medium`) | Write and update tests, including test changes requested in review. |
| Research and execution | Claude Haiku 5.5 (`--agent claude --model claude-haiku-5-5`) or GPT-Luna 6 (`--agent codex --model gpt-6-luna`) | Research the repository and external sources, use tools, run commands and checks, and collect evidence for the other roles. |

Keep one implementation owner per feature. For Sonnet, use a Sonnet model ID supported by the host and account. Delegate research, shell commands, external tool calls, builds, and test execution to Luna or Haiku. Use both when they have independent assignments. The coordinator uses Orca commands to manage the run, and each worker uses the editing tools needed for its assigned deliverable. If the host or account cannot launch any eligible model at the required effort for a role, report the blocker and ask before changing that role's model or effort requirements.

## Run the feature

1. **Research with Luna or Haiku.** Gather the relevant code paths, existing behavior, constraints, and candidate verification commands. Include file references, sources, and any baseline failures that matter to the request.
2. **Plan with Opus at medium effort.** Give Opus the user request and research findings. Get a plan with acceptance criteria, expected file changes, edge cases, and verification steps. Resolve any material scope decisions before handing off the plan.
3. **Implement with Sonnet or Sol and assign test writing to Sol at medium effort.** Give workers the plan and research. Follow the plan's order for application and test edits, and keep one writer per file. Collect the changed files, implementation and test notes, and any deviations. Route command requests to Luna or Haiku in the feature worktree.
4. **Verify with Luna or Haiku.** Run the relevant checks against the application and test changes. Return the worktree and revision or diff tested, exact commands, exit codes, and failure details. Send regressions to the worker responsible for the affected code or tests and rerun affected checks after fixes.
5. **Review with Opus at high effort.** Send the original user request, plan, actual diff, and verification results to Opus. Have Opus check each user requirement and acceptance criterion against the implementation and supporting evidence. Ask for approval or findings with file references and severity, including any unmet requirements or verification gaps. Route fixes to the worker responsible for the affected code or tests, rerun checks through Luna or Haiku, and return the updated diff to Opus for review at high effort. Report completion after the latest changes pass the applicable checks and Opus approves. Report any unresolved blocker or verification gap with the outcome.

## Orca handoffs

- Load the guide with `orca skills get orchestration`, using the executable identified by `ORCA_CLI_COMMAND` when set. Follow the installed guide for dispatch, recovery, and worker reports. Use `orca orchestration`, including `worker-start` and `send`, for these roles.
- Start a local worker with `orca orchestration worker-start --environment local --worktree current --agent <agent> --model <model-id> --spec-file <path>`. Add `--effort` where specified in the role table. Include the user goal, role, input artifacts, allowed edits, exact target worktree, and expected evidence in each task spec.
- Use the current feature worktree when it is safe to share. If isolation is needed, use Orca to create the feature worktree and give implementation, test writing, verification, and review the same target. Keep one writer per file. Give verification and review the exact application and test changes, including uncommitted files where relevant.
- Use `orca orchestration send --to dispatch:<dispatch_id> --subject <topic> --body-file <path>` for follow-ups. Follow Orca's receipts and resume on its wake messages. Read each result before starting a phase that depends on it, since `worker_done` reports completion of the assignment and can include failed checks or review findings.
