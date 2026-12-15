# UX Spec: Pagination & Data Loading

Loading, bounded-history, and search-navigation behavior across the DartClaw web UI. Current through the 0.27 working-tree
implementation. Focused storage, template, and controller contracts pass; the retained joined browser and visual cases
remain pending.

## Per-Component Loading Strategy

| Component | Implemented behavior | Paging/window | Failure and recovery |
|-----------|----------------------|---------------|----------------------|
| Active conversation inbox | Stable server order with browser-local draft overlay and orthogonal state filters | Opaque keyset cursor; initial and subsequent pages are bounded | Invalid/stale cursors fail explicitly; refresh preserves server truth and does not duplicate the boundary row. |
| Settled conversations | Separate readable and writable tail with Restore | Opaque keyset cursor and **Next page** | Restore or new work removes the row from the settled tail; stale revisions are rejected. |
| Message history | Latest 200 visible messages on initial conversation render | **Load earlier messages** prepends 50 at a time | Loading exposes a skeleton; failure retains the button and current window for retry. |
| Exact-message navigation | Server resolves the authorized session/message pair before navigation | A bounded window of up to 100 earlier and 99 later messages surrounds the target | Missing, deleted, hidden, or newly unauthorized targets show an unavailable notice and a safe return link. |
| Current-conversation search | Server search over the whole authorized conversation, independent of the loaded DOM | Bounded result list (20 by default, 100 maximum) with exact total and stable message citations; no paging cursor is exposed | Newer queries supersede stale responses; backend failure is shown as unavailable, not an empty result. |
| Global conversation search | Owner/admin search across authorized conversations with lifecycle and project filters | Bounded result list with the same limit contract; no paging cursor is exposed | Candidate and target authorization are checked again before exact-message navigation. |
| Audit log | Existing server-rendered table | Existing page controls | Outside the 0.27 conversation contract. |
| Recent runs | Bounded recent list | Existing surface behavior | Outside the 0.27 conversation contract. |

## History Window Behavior

- Loading an earlier window records the first visible message as the anchor, prepends only authorized visible records, and
  restores the anchor's viewport position after the swap.
- Background snapshot refresh records and restores scroll position, focused history action, and text selection. It does not
  reset the user to the newest message.
- Restart reconciliation rebuilds the window from committed message and attempt state. Incomplete or superseded records
  stay hidden; failed and cancelled attempts remain visible with their available actions.
- Approval and tool records stay grouped with the message/attempt that owns them. Their controls are resolved against the
  current request identity rather than copied from an older page snapshot.

## Search Navigation

Conversation search is rendered in the **Find in conversation** dialog and the global Cmd/Ctrl+K dialog; the standalone
`/search` wireframe is not a shipped route. Opening a result navigates to `/sessions/<id>?message=<messageId>`, where the
server returns the bounded target window. Query, selected result, return position, and an ordinary browser-local draft are
restored when the user returns. Search snippets are escaped, and a result disappearing between search and navigation is
reported without exposing another principal's conversation.

## Responsive, Empty, Loading, and Reduced-Motion States

- The load-earlier control and settled **Next page** remain keyboard reachable and at least the canonical touch-target size.
- Empty filtered inboxes explain that no conversations match and provide **Clear filter**. Empty search distinguishes a
  successful zero-result response from an unavailable backend.
- Loading indicators reserve their target area. Failed loads keep prior content and an available retry path.
- Mobile navigation uses the off-canvas drawer without changing cursor or history semantics.
- Reduced-motion mode removes non-essential transitions; loading labels, focus movement, and live-region status remain.

Physical phone keyboard, safe-area, paste/upload, and screen-reader qualification is still pending. The running Ubuntu VM
and paused Windows VM establish availability only; they do not satisfy Linux Docker or Windows artifact evidence.
