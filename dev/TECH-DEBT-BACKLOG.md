# Tech Debt Backlog

<!-- Open items that cannot be fixed without a requirements input or an architecture decision; a fix possible
     now is made now, never logged here. Resolved entries are deleted; milestone PRDs and CHANGELOG are the record.
     Entry shape: `### TD-<next unused number> – {title}` under its severity heading, then `**Impact**`, `**Found**`
     (date and source report, story, or run), `**Affects**` (locations), `**Context**` (the symptom), `**Needs
     decision**` (the named blocker), `**Trigger**`, and `Last reviewed: <date>`. -->

## High
<!-- Severity: blocks correctness, security, or critical workflow. Address with priority. -->

### TD-151 – Agents can write the worktree root and the workspace repository's gitdir

**Impact**: security – a racing container process can redirect host Git in a task worktree; workspace git sync is off under containers
**Found**: 2026-11-19, 0.28.1 review round 3 Finding 13 follow-up (0.28.1 PRD § Review rounds)
**Affects**: `security_wiring.dart` / `security_profile.dart` (owner-workspace mounts), `task_wiring.dart` (worktree root), `host_worktree_git.dart`, `workspace/workspace_git_sync.dart`

**Context**: every owner-workspace container mounts all of `<workspaceDir>` read-write, including `.dartclaw/worktrees` and the workspace repository's `.git/`. `runHostWorktreeGit` checks for tampering before they act, but a running container process can swap a path between check and use. Workspace git sync is not registered under container isolation, because the agent owns that repository's config, so memory and wiki backups stop there.

**Decided**: [ADR-069](adrs/069-standing-workflow-container-with-bash-and-git-inside.md) D6. Its mount story in 0.34 implements the layout and removes this entry.

**Trigger**: planning 0.34.

Last reviewed: 2026-12-26

## Medium
<!-- Severity: maintainability, clarity, or non-critical correctness. Schedule deliberately. -->

### TD-163 – A Claude workflow step cannot edit the project's `.claude/skills/`

**Impact**: capability – `propose-improvements` reports a fix for a Claude skill in `skill_suggestions` instead of putting it in its pull request
**Found**: 2026-12-30, first live run of `propose-improvements`
**Affects**: `claude_code_harness.dart` and `claude_code_harness_control.dart` in `packages/dartclaw_core/lib/src/harness/`, `plugin/skills/propose-improvements/SKILL.md`

**Context**: Claude Code refuses an unattended write under `.claude/` ([protected paths](https://code.claude.com/docs/en/permission-modes)). It works with `--permission-prompt-tool stdio` when the host answers allow, but the step could then write a skill and call it, which runs shell commands before the execution-surface hold.

**Needs decision**: whether the pull request is worth that change to [ADR-016](adrs/016-multi-provider-harness-architecture.md), where the permission handler decides nothing.

**Trigger**: an owner who wants Claude skill fixes in the pull request.

Last reviewed: 2026-12-30

## Low
<!-- Severity: cosmetic, minor consistency, or opportunistic cleanup. Address when convenient. -->
