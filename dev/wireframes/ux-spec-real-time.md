# UX Spec: Real-Time Update Patterns

Per-page refresh and live-data behavior across the DartClaw web UI. Current through the 0.27 working-tree implementation.
Focused Dart and static interaction contracts pass; the retained browser/visual cases and physical-device and screen-reader
qualification remain pending release evidence.

## Per-Page Refresh Strategy

| Surface | Mechanism | Status | Details |
|---------|-----------|--------|---------|
| Conversation | Turn SSE + durable snapshot refresh | Implemented; browser qualification pending | The active response streams into the message list. Conversation invalidations refresh the authoritative snapshot, queue, recovery state, and bounded history without replaying a submission. |
| Conversation inbox and attention | Global SSE + authenticated JSON refresh | Implemented; browser qualification pending | Conversation changes refresh stable inbox order, counts, filters, attention state, settled pages, and elapsed state. A passive viewer never becomes a submission authority. |
| Health Dashboard | Polling | Planned | Currently static on page load. A future implementation may poll `/api/health`; no interval is part of the shipped contract. |
| Settings | Static | N/A | Settings load on navigation and save through form submission. Channel status badges refresh on navigation. |
| Scheduling Status | Static | N/A | Recent state loads on navigation. No periodic refresh is currently promised. |
| Pairing Pages (WhatsApp, Signal) | Route-specific | N/A | Pairing behavior is owned by each channel surface, not by the conversation refresh contract. |
| Session Info | Static | N/A | Effective context and retained telemetry load on navigation. |

## Conversation Streaming and Control

- Submitting a durable draft creates one stable submission identity. A failed response leaves that draft available; an
  acknowledgement clears only the submitted revision.
- While a turn runs, the textarea remains editable and the primary action becomes **Queue**. **Steer** stops the current
  cancellable turn and submits the follow-up; **Stop** cancels the active turn and holds pending messages.
- The queue is projected from the durable conversation snapshot. Queued entries can be edited, removed, or released by
  expected conversation revision. A stale mutation is rejected and refreshed instead of being applied optimistically.
- A stream disconnect does not declare the turn failed. The page shows a recovery notice, polls the authoritative turn
  and conversation state, and restores the settled result or a truthful failure.
- New activity does not pull a reader away from older history. The page offers **Jump to latest** when the reader is not
  at the bottom.

## Drafts and Page Lifetime

Ordinary conversation drafts are stored per session in browser IndexedDB. The stored revision includes text, references,
attachment metadata and accepted file bytes. Reload restores the draft without sending it. Conflicting revisions remain
recoverable, and save/quota failures expose retry, copy, and download actions.

Temporary-conversation drafts are held only by the current page. Navigation, reload, explicit end, or page destruction
clears them. Temporary pages disable HTMX history capture and return `Cache-Control: no-store`; that boundary does not
claim deletion of provider processing or external tool effects.

Offline pages keep drafting available but disable submission. Reconnection announces that the draft should be reviewed
before sending. Browser-local draft presence is overlaid on the server-owned inbox and is never presented as cross-device
state.

## Focus, Announcements, and Motion

- Queue, stop, steer, copy, approval, connection, draft-save, and recovery transitions use the conversation's polite live
  region; blocking recovery uses an alert.
- History refresh preserves scroll anchor, text selection, and the focused message action. Exact-message navigation focuses
  the target after the bounded window loads. Async refreshes do not steal focus.
- Dialogs move focus to their first useful control and return it to the opener on close. The mobile drawer traps focus while
  open and restores it when dismissed.
- Reduced-motion mode suppresses non-essential movement while retaining text, badges, live-region announcements, and all
  state transitions.

## Connection and Recovery States

| State | Visual indicator | Behavior |
|-------|------------------|----------|
| Connected | No warning | SSE and snapshot refresh are available. |
| Turn streaming | Streaming message and turn-status panel | Composer remains editable; Queue is available and supported Stop/Steer actions are exposed. |
| Disconnected | Connection/recovery notice | Drafting remains available, submission is disabled, and the active result is reconciled after reconnect. |
| Worker interrupted | Warning banner | Retained history remains visible; the next message can restart the worker and explicit retry creates a new attempt. |
| Restart recovery | Session-scoped recovery notice | Committed messages, attempts, queue state, and draft identity are reconciled without automatic replay. |
| Empty | Empty conversation and enabled composer | Focus begins in the composer when the conversation is writable. |
| Error | Inline failure or recovery action | The user can retry the retained input, recover a draft revision, or keep the failed record visible. |

Physical iOS Safari and Android Chrome keyboard, safe-area, paste/upload, target-size, and screen-reader behaviors remain a
release hold until actual device evidence is attached. Emulated viewports and static contracts do not close that row.
