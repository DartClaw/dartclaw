# Cole Medin Agent Research - DartClaw Relevance Analysis

## Session flush and team recall, 2026-12-15

Reviewed Cole Medin's [Claude Code Second Brain](https://www.youtube.com/watch?v=TNUPV_hMCo0) using the full English auto-captions (00:00–18:14), selected frames and the [demo source](https://github.com/coleam00/claude-code-second-brain/tree/a6311b5558e22f536ffa0c1f7b947d5735d142c4). The comparison below uses DartClaw `5fae73cf8`.

| Demonstration | DartClaw implication |
|---|---|
| [08:07](https://youtu.be/TNUPV_hMCo0?t=487) A session summary includes a pending question. [08:19](https://youtu.be/TNUPV_hMCo0?t=499) A later reflection selects items for longer retention. | Separate a conversation handoff from durable publication. In [0.31](../../prd.md#team-conversations), exercise an ordinary tool-free discussion that never reaches compaction. On request, return a source-linked summary of decisions, rationale, assigned actions and unanswered questions to that conversation. Save only reviewed items under the destination's authority. |
| [08:44](https://youtu.be/TNUPV_hMCo0?t=524) Current state sits above a dated history. [09:10](https://youtu.be/TNUPV_hMCo0?t=550) Newer evidence exposes a stale workshop date. | Retain originals and temporal graph history. Pass validity and invalidation to synthesis. Test current, as-of and conflicting evidence through the existing read tools. |
| [16:19](https://youtu.be/TNUPV_hMCo0?t=979) A weekly review compares commitments and cites overdue work. | Candidate for a read-only recipe using existing schedules and authorized sources. A report spanning a workspace cannot inherit a single channel's audience. |

The demo's [hook](https://github.com/coleam00/claude-code-second-brain/blob/a6311b5558e22f536ffa0c1f7b947d5735d142c4/.claude/hooks/_flush_common.py) reads provider history on both session end and pre-compaction. Its [separate model call](https://github.com/coleam00/claude-code-second-brain/blob/a6311b5558e22f536ffa0c1f7b947d5735d142c4/.claude/scripts/memory_flush.py) has no tools and guards against recursion. A provider process can end many times in one DartClaw thread. DartClaw's own `SessionEndedEvent` fires on deletion. Neither event is a safe instruction to retain information.

The [daily log](../../../../../packages/dartclaw_runtime/lib/src/turn_runner_memory.dart) skips ordinary turns without tools. The opt-in [journal](../../../../../packages/dartclaw_runtime/lib/src/behavior/memory_journal.dart) reviews today's log at 22:00 by default. A late entry can miss both that run and tomorrow's. The journal cannot establish complete session coverage.

**[First Dreaming slice in 0.31](../../prd.md#dreaming).** If automated capture is enabled, process eligible completed turns since the last successful source position per conversation and audience. Test a late message, a missed day, a retry, an overlapping compaction and a changed reader. Deduplicate by source identity. Bound calls and input, accept no findings, and never mine a deleted or temporary conversation. A long-lived thread need never formally end.
