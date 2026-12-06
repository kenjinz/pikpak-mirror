## Feature work in Orca

Use Orca supervised orchestration for feature implementation. The session that receives the feature request coordinates the run, checks each handoff, and reports the outcome. If Orca gives you Task and Dispatch IDs, follow that assignment and report through Orca. The coordinator owns dispatch and sequencing for the feature. The coordinator dispatches, reads reports, and calls decision models. It does not edit application or test code.

| Role | Model and Orca launch flags | Responsibility |
| --- | --- | --- |
| Planning | Claude Opus, medium (`--agent claude --model claude-opus-5-5 --effort medium`) | Turn the user request and research findings into a plan with acceptance criteria. |
| Implementation | GLM 5.3 (`--agent opencode --model opencode-go/glm-5.3`). Usage-limit fallback: Claude Sonnet 5.5 (`--agent claude --model claude-sonnet-5-5`). | Implement the plan and fix findings in the application code. |
| Test writing | DeepSeek V4 Pro (`--agent opencode --model opencode-go/deepseek-v4-pro`). Usage-limit fallback: GPT-Sol 6.2 (`--agent codex --model gpt-6.2-sol`). | Write and update tests from the plan's acceptance criteria, including test changes requested in review. |
| Implementation review | GPT-Sol, high (`--agent codex --model gpt-6.2-sol --effort high`) | Review the application and test code against the plan and acceptance criteria. |
| Research and execution | Claude Haiku 5.5 (`--agent claude --model claude-haiku-5-5`) or GPT-Luna 6 (`--agent codex --model gpt-6-luna`) | Research the repository and external sources, run commands and checks, and collect evidence for the other roles. |
| Progress notes | DeepSeek V4.1 Flash (`--agent opencode --model opencode-go/deepseek-v4.1-flash`). Usage-limit fallback: Claude Haiku 5.5 (`--agent claude --model claude-haiku-5-5`). | Write and update the run's progress file. |
| Final acceptance | Claude Opus, high (`--agent claude --model claude-opus-5-5 --effort high`) | Re-read the original request, plan, diff and evidence, then decide whether the task is complete. |
| Decision only | Jev, with Luna 6 Decision as fallback (decision API, see below) | Answer a narrow choice, yes/no or score question. No edits, no free-text reasoning. |

Opencode workers use the `opencode` agent id. `opencode2` rejects `--model` ("does not support launch-time model selection"), so it cannot pick GLM or DeepSeek. Opencode workers take no `--effort`, and model selection needs an existing worktree, so start them with `--worktree current` or another existing worktree. Keep one implementation owner per feature and one writer per file. The coordinator uses Orca commands to manage the run, and each worker uses the editing tools needed for its assigned deliverable. Use the listed fallback automatically when it applies. Report the blocker and ask before making any other change to a role's model or effort. Opencode lists models your plan cannot use, so a model that is listed can still fail to launch.

## Run the feature

1. **Research with Luna or Haiku.** Gather the relevant code paths, existing behavior, constraints, and candidate verification commands. Include file references, sources, and any baseline failures that matter to the request.
2. **Plan with Opus at medium effort.** Give Opus the user request and research findings. Get a plan with acceptance criteria, expected file changes, edge cases, and verification steps. Resolve any material scope decisions before handing off the plan.
3. **Implement and write tests in parallel.** There is no separate design review: Opus's plan is the design, and Sol's review plus final acceptance catch design flaws. Start with GLM and DeepSeek V4 Pro. Give both workers the approved plan and research. The test writer works from the acceptance criteria and the implementer owns the application code, in separate files. Collect the changed files, implementation and test notes, and any deviations. Route command requests to Luna or Haiku in the feature worktree.
4. **Verify with Luna or Haiku.** Run the relevant checks against the application and test changes. Return the worktree and revision or diff tested, exact commands, exit codes, and failure details. Send each failure to the worker that owns the affected code or tests. When it is unclear whether the test or the code is wrong, ask a decision model, then route the fix. Rerun affected checks after fixes.
5. **Review the code with Sol.** Use a separate worker from the test writer, including when Sol wrote the tests. Send Sol the request, plan, actual diff, and verification results. Ask for approval or findings with file references and severity, including unmet acceptance criteria. Route fixes to the owning worker, rerun checks, and return the updated diff to Sol. Allow at most 2 fix rounds, then escalate. A finding that shows a design flaw goes back to Opus to revise the plan.
6. **Final acceptance with Opus at high effort.** Send Opus the original user request, the plan, the full diff, the verification results, and the review outcome. Opus goes through every requirement and acceptance criterion again, checks that the evidence shows each one works, and returns `complete` or `not complete` with the gaps. Route gaps to the owning worker, rerun checks and Sol's review for the changed code, then ask Opus again.
7. **Clean up.** After Opus says `complete`, delete the progress files (see Progress files). Report the outcome, the evidence, and any open blocker or verification gap.

## Escalation

- When OpenCode Go confirms its usage quota stopped the implementation, test-writing or progress-notes worker, use that role's fallback from the table. Let transient retries continue. Follow Orca recovery to confirm the original worker is settled before transferring file ownership. Resume the same task in the same worktree with its partial changes intact. Give the fallback worker the last known state and verification results, and record the handoff in the progress file.
- Stop a loop after 2 rounds without approval. Ask a decision model a narrow question about the disagreement. Act on its answer only at confidence 0.7 or higher. Below that, or when the answer would change the plan or acceptance criteria, ask the user.
- Live sync, migration, and deletion checks against the owner's PikPak account need the user's explicit authorization, as in [project checks](project-checks.md). Pushing needs the user's approval too.

## Decision models

Decision models answer structured questions through opencode's `experimental.generate.decisions` endpoint. They are not workers, so the coordinator calls them directly instead of using `worker-start`.

- Primary: `{"id":"jev-1.13-free","providerID":"opencode"}`. Fallback: `{"id":"gpt-6-luna-decision","providerID":"opencode-go"}`. `opencode-go/jev-1.14` is declared but returned "Model not found" on this account; try it again after the plan changes.
- Write the request JSON to a file with your file tool. Send it from Git Bash, because Windows PowerShell 5.1 strips the quotes inside JSON:

```text
opencode api experimental.generate.decisions --data "$(cat <request-file>)"
```

- The body is `{"model":{...},"input":[{"type":"text","text":"..."}],"questions":[{"type":"choice"|"predicate"|"score","name":"...","instructions":"...", ...}]}`. Choice questions need `choices`, score questions need `levels`. Read `answers[].probability` or `confidence` from the reply.
- Send excerpts only. Never include credentials, recovery keys, private config, or account data. The free Jev tier's data terms are not known.

## Progress files

- The progress writer keeps one file per run at `.orca-progress/<feature-slug>.md` in the feature worktree. `.orca-progress/` is git-ignored, so it is never committed.
- Update it at each phase change with the phase, the dispatches started, results, open findings, and the next step. Give it facts from the workers' reports, not new analysis.
- After Opus approves in step 6, the coordinator deletes the files this run created and checks that `git status` shows no leftover progress files. If the run stops without approval, keep them and tell the user.

## Orca handoffs

- Load the guide with `orca skills get orchestration`, using the executable identified by `ORCA_CLI_COMMAND` when set. Follow the installed guide for dispatch, recovery, and worker reports. Use `orca orchestration`, including `worker-start` and `send`, for these roles.
- Start a local worker with `orca orchestration worker-start --environment local --worktree current --agent <agent> --model <model-id> --spec-file <path>`. Add `--effort` where the role table specifies it. Include the user goal, role, input artifacts, allowed edits, exact target worktree, and expected evidence in each task spec.
- Use the current feature worktree when it is safe to share. If isolation is needed, use Orca to create the feature worktree and give implementation, test writing, verification, and review the same target. Keep one writer per file. Give verification and review the exact application and test changes, including uncommitted files where relevant.
- Use `orca orchestration send --to dispatch:<dispatch_id> --subject <topic> --body-file <path>` for follow-ups. Follow Orca's receipts and resume on its wake messages. Read each result before starting a phase that depends on it, since `worker_done` reports completion of the assignment and can include failed checks or review findings.
