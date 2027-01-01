# ADR-074: Commit server writes on the PostgreSQL session that owns the lock

## Status

Accepted 2026-12-21 for 0.33. Clarified 2026-12-25 for operator recovery and 2026-12-26 for scheduled run records. Amends the serving connection and
recovery rules in [ADR-045](045-pluggable-database-backend.md) §4 and §8(a).
[ADR-060](060-postgresql-only-storage.md) §5 and the recovery order in
[ADR-073](073-server-storage-and-recovery.md) remain in force.

## Context

In 0.31 one connection holds the advisory lock and a pooled connection commits the transaction.
After the final statement, the callback can return during quarantine or after recovery. In both
cases the pool can still commit. Refusing new calls leaves that transaction alive.

The required boundary is acquisition by the next owner on one writable PostgreSQL primary.
A transaction left open on the previous session must never commit after that handover.
A commit already processed before handover can survive a lost reply. The client cannot infer
its outcome from a disconnect.

### Experiment

On 2026-12-18 the experiment ran on local branch `spike/postgres-writer-ownership`
(commit `32bf84cf4`, based on `5fae73cf8`). The interlock, backend and dispatch policy
were unchanged between that base and the 0.31 release.
Run `PATH="/opt/homebrew/opt/postgresql@16/bin:$PATH" bash dev/spikes/ownership.sh`
in a checkout of that branch. See `dev/spikes/ownership.md` there for the procedure.
Dart 3.14.0, postgres 3.5.12 and PostgreSQL 16.15. An independent connection counted
committed receipts. Each of three rounds produced the same results.

| Intervention after INSERT | Committed rows per attempt |
| --- | --- |
| Terminate the separate lock session, finish the pooled transaction during validation / after recovery | 1 / 1 |
| Terminate the session that both wrote and held the lock, attempt COMMIT on that dead session with replacement admission closed / open | 0 / 0 |
| Explicitly unlock the live writer, let a rival acquire, then commit on the original connection | 1 |
| Drop the COMMIT request after dispatch / drop only its reply | 0 / 1 |

The first pair used the existing interlock, schema gate and backend. The candidate used the
driver and a simulated admission gate. It rejected stale queued work and accepted fresh work.
Both network cuts produced `StorageUnknownOutcomeException` after exactly one dispatch through
the existing policy. This experiment did not exercise a running server or its readiness endpoint.

## Decision

### 1. Keep the lock through the last possible commit

Give the existing `PostgresInterlock` and `PostgresBackend` one dedicated, non-recycled
PostgreSQL session for ownership and serving writes. Acquire the existing session lock before
schema preparation. Serialize complete transactions from BEGIN through COMMIT or ROLLBACK.
An operation inside a transaction uses its connection directly. Other work waits outside it.

Initially route all general-purpose serving SQL through that session. Include autocommit,
prepared handles, callbacks and `query`, which can issue `INSERT … RETURNING`. Never classify SQL
by parsing its text. Reserve pooled concurrency for explicitly read-only work enforced by PostgreSQL
outside a write transaction. No transaction pooling or transparent reconnect on the owner path.
Mutating maintenance commands must also acquire the same lock or run through its owner.

On shutdown close admission first, drain or abort the transaction and retire the session. Never
explicitly unlock a live session with work outstanding. If draining cannot be proved, close the
connection and leave acquisition to PostgreSQL. Only the interlock may manage the lock.

### 2. Recover automatically within ten minutes

The interlock owns one readiness state shared by storage and runtime. On detected loss or inability
to verify ownership, immediately retire the current session identity, report unready and refuse new
requests, channel intake, scheduled work and external dispatch. Keep liveness and diagnostics
available. Bound both queue waits and ownership checks, including time spent behind a busy writer.

Capture the current identity at work admission. Check it after waiting and before dispatch, including
COMMIT. Invalidate queued work, continuations and statement handles from a retired session. An old
operation can never borrow the replacement's identity. This process-local identity is independent
of the durable schema epoch. The shared session closes the race between the check and COMMIT.

Keep the existing ten-minute recovery budget from detection of ownership loss. Retry transient
connection failures within that single budget. Reacquire on a fresh session with ordinary admission
closed. Validate the server version, schema and active installation, then reconcile interrupted
operations under the new owner. Isolate unresolved work as described below. Confirm the same
session still owns the lock before reopening.

Exit with a nonzero status if another owner holds the lock, compatibility validation fails or
the ten minutes expire before safe recovery. Before promoting a replacement host, the operator
must stop or isolate the former host from the database, shared files and external destinations.

### 3. Let each domain reconcile proven outcomes automatically

Keep ADR-045's retry policy. Retry only proven pre-dispatch failures within the same valid admission.
Once a commit or autocommit response is uncertain, report the unknown outcome. Reconcile under
validated ownership using the operation's stable identity and receipt committed with its mutation.
A matching receipt proves the recorded result. An absent receipt alone cannot disprove an external
effect. Never turn a connection error into an automatic replay.

Keep external I/O outside transactions. Persist a claim before dispatch. A crash between that claim
and recording the result leaves the effect uncertain, even if the request may never have left the
host. An earlier file or provider request may still complete after reacquisition, even on the
same host. An unchanged target on the first read cannot establish that the request failed. Block
the operation and conflicting work until the outcome is known or the previous attempt can no
longer take effect and its result has been checked. Allow unrelated work once ready.

Each domain owner automatically records a confirmed result once. For example, verify a pending
file write against its operation ID, target and expected digest before marking it complete.
Resume only work proven unsent or otherwise safe. If the owner cannot establish the result,
surface the operation ID and uncertainty for manual reconciliation. The database lock cannot
retract a sent message, stop an isolated host or arbitrate between independently writable
database copies.

Use authenticated operator status to inspect the ID while serving. Stop the server to record
evidence through the offline CLI under the same lock. The owner checks the expected state and
evidence. Only confirmed completion or proof of non-execution with late completion excluded
releases the conflict. Recording evidence never dispatches work. After a restore, even a queued
snapshot can predate a send. Before starting the replacement, use the same offline command and
owner to hold such work as uncertain. Keep it held until independent evidence resolves it.

### 4. The fire ledger decides reruns, the run record follows

`schedule_fires` alone decides which scheduled fire may run and rerun. A rerun keeps the fire's ID, so the
`prompt_job_runs` record its earlier attempt left starts over, whether that record reads `running` after a lost
writer or `failed` after a server stop. A `completed` record never reopens. Refusing a retired attempt is the
writer session's job (§2), never the record's status. Letting the old record block the rerun left a successful
run `failed` in the history and stopped Dreaming, which needs its record before it reads a source.

## Consequences

One long transaction can delay unrelated work. If the writer saturates under actual load, check queue wait,
durable acknowledgement latency and health-check delay before changing connection routing. Keep
provider calls, file operations and network delivery outside the writer. Differentiate saturation
from a lost connection. A managed deployment must preserve a direct, session-affine writer.

**Reversal** is a two-way door for connection routing. A different implementation must pass the
same handover and ambiguous-commit checks. This decision adds no persistent ownership counter,
lease table or migration. The existing external-effect and receipt contracts survive a routing change.

## Alternatives Considered

1. **Floor option — keep separate sessions and add a final check.** A generation check catches
   stale callbacks. Ownership can still change after the check and before a pooled COMMIT.
2. **Coordinate pooled writers in PostgreSQL.** A database barrier could force takeover to wait
   for old transactions. It must cover every write path and deal with stalled holders. A counter
   checked once does not provide that barrier. Revisit if measurements justify parallel writers.
3. **Restart on every loss.** This simplifies retiring callbacks but interrupts unrelated work
   and changes ADR-045 recovery. Exiting after detecting loss cannot undo an already dispatched
   commit on another connection.
4. **Require operator intervention for every interruption.** A transient outage would stop service
   even when the owner can reacquire the lock and verify every receipt.
5. **Centralize reconciliation in a generic recovery engine.** Only the domain owner knows what
   proves delivery, which other operations conflict and when resuming is safe.

## Implementation Notes

- Repeat the experiment against the integrated serving path. Observe readiness and refusal at
  ingress while revalidation is paused. Verify rejection of a stale callback and prepared write
  after recovery. Exercise shutdown, a busy writer, failed validation and a competing owner.
  Advance the recovery clock across ten minutes and verify that retries never reset the deadline.
- Check every mutating entry point, including index rebuilds. Prove a pooled read cannot change
  durable application data. Verify recovery can run without waiting on the closed public gate.
- Interrupt before external dispatch, after dispatch without a receipt and after confirmation.
  Delay a receiver until after reacquisition and verify that conflicting work stays blocked.
  Count deliveries by stable ID at a test receiver. Verify host exclusion before replacement.
  Repeat on the selected deployment profile. The spike does not qualify failover or throughput.

## Project Compliance

One serving process and one primary fit the current deployment. Extend the existing storage owners
and keep deterministic admission under [ADR-054](054-model-first-delegation-and-one-authority-per-concern.md).
Standalone execution and the wider runtime ownership design stay outside this decision.

## References

- [PostgresBackend](../../packages/dartclaw_core/lib/src/storage/postgres_backend.dart), [PostgresInterlock](../../packages/dartclaw_core/lib/src/storage/postgres_interlock.dart) and [dispatch policy](../../packages/dartclaw_core/lib/src/storage/postgres_dispatch_policy.dart)
- [Runtime storage wiring](../../packages/dartclaw_runtime/lib/src/runtime/storage_wiring.dart) and [index rebuild](../../apps/dartclaw_cli/lib/src/commands/rebuild_index_command.dart)
- PostgreSQL 16 [advisory locks](https://www.postgresql.org/docs/16/explicit-locking.html#ADVISORY-LOCKS) and [connection termination](https://www.postgresql.org/docs/16/protocol-flow.html#PROTOCOL-FLOW-TERMINATION)
