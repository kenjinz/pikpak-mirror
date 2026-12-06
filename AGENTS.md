# PikPak Sync project instructions

## Branching

Before editing for a feature or bug fix, check the current branch. Work on a branch dedicated to that task. If the current worktree already has a branch for the task, reuse it. Otherwise, create and switch to a dedicated branch before editing. Keep `main` free of direct feature and bug-fix edits and commits.

After a branch's pull request is merged, delete the branch on the remote and locally. Before deleting a branch that has no merged pull request, confirm it has no unmerged commits (`git rev-list --count origin/develop..<branch>` is 0). Never delete `main`, `develop`, or `release/*` branches.

## Task rules

Read only the rule files that apply to the current task.

- Read [Orca feature workflow](rules/orca-feature-workflow.md) when coordinating or implementing a feature, or when Orca assigns Task and Dispatch IDs.
- Read [Project context and checks](rules/project-checks.md) when you need project context, change or verify application behavior, or plan a live PikPak check.
