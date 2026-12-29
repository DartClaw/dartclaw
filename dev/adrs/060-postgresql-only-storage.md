# ADR-060: PostgreSQL server storage and standalone workflow files

## Status

Amended 2026-12-18 by [ADR-073](073-server-storage-and-recovery.md) for 0.32. Its server storage
boundaries replace the affected parts of decision 4 below. Decision 7 still governs standalone workflows.

Accepted – 2026-09-20, for implementation in 0.27. The owner approved PostgreSQL-only storage, native local setup,
optional pgvector and a separate temporary migration tool as one additional story before final qualification.
The 0.27 working tree implements this decision; released 0.26.1 and 0.26.2 support both databases.

Amended 2026-09-29: standalone workflow execution must remain self-contained. Its execution records use plain
files, with no database installation or connection configuration. The original removal incorrectly extended the
server's PostgreSQL requirement to this separate launch mode.

Amended 2026-12-08: the temporary SQLite converter is removed in 0.29. Its only users were the maintainer's own
deployments, and it refused real stores upgraded from before 0.26 (an orphan nullable column the pinned manifest did
not list). Upgrading from 0.26.x is a fresh start that keeps canonical files; the Implementation Notes paragraphs on
the converter are historical.

For 0.27, this supersedes ADR-045's SQLite-default/dual-backend policy, ADR-048's requirement to bundle SQLite,
and ADR-050's SQLite vector-storage branch. Their other contracts remain unless explicitly changed below.

## Context

The 0.26 release retained SQLite for installation without a database server and added PostgreSQL as an opt-in.
The implementation maintains two schema gates, full-text implementations and vector implementations, plus database
selection, SQL compatibility, tests and native SQLite packaging. Shared repositories reduce duplication but do not
remove backend verification or deployment differences.

The owner now prioritizes removing this ongoing cost. PostgreSQL already implements authoritative relational storage,
language-aware full-text search and optional pgvector search. Native PostgreSQL operation avoids a container prerequisite;
ordinary lexical search does not require the vector extension or embeddings.

## Decision

1. **One database engine.** PostgreSQL is the sole supported engine for server-owned authoritative relational records
   and derived database indexes. Remove runtime SQLite paths, dependencies and assets, including legacy-store probes.
   Database-dependent commands fail clearly when PostgreSQL is unavailable; there is no SQLite fallback.
2. **Native default setup.** Document and qualify native PostgreSQL on supported operating systems. The OS service
   manager owns its lifecycle. Reuse existing PostgreSQL installations where possible; local containers and remote
   databases remain optional deployment choices. Do not add a bundled server or DartClaw process supervisor.
3. **Optional vectors.** Fresh lexical-only setup needs plain PostgreSQL. Existing hybrid search remains opt-in and
   requires administrator-provisioned pgvector plus the selected embedding provider. Enabling hybrid without its
   prerequisites retains an explicit refusal; it must not silently claim semantic search is active.
4. **Existing file authorities.** Retain filesystem storage for sessions/messages, canonical memory/wiki, config,
   credentials, project metadata, logs and instance-local recovery/deduplication. This is not a move of all state into SQL.
   The database and authoritative files remain separate backup targets. External harness-owned databases are out of scope.
5. **Existing security and ownership.** Preserve connection/TLS posture, credential references/redaction, restricted
   runtime credentials, the PostgreSQL serving interlock and current-schema compatibility gate. Native database setup
   changes neither harness placement nor agent container-isolation policy.
6. **Bounded removal.** Reuse the PostgreSQL implementation and useful domain/transaction/search interfaces. Remove
   abstractions or branches that only serve engine selection when their callers can be simplified together. Do not
   introduce an ORM, generic migration framework or a permanent SQLite compatibility mode.
7. **Standalone workflow files.** `dartclaw-workflow` and `dartclaw workflow --standalone` select a versioned JSON
   execution checkpoint at `<data_dir>/standalone/execution.json`. The same task, execution and workflow repository
   contracts share one file transaction owner. A process mutex and stable OS lock serialize reload, mutation and
   atomic replacement; failures before publication leave the previous checkpoint intact. No SQL emulation or
   database fallback is involved. Standalone sessions, turn recovery and KV are also isolated under `standalone/`.
   A separate process ownership lock permits one executing runtime per data directory; parallel workflow steps
   remain supported. Read/control commands can coexist with the owner. New standalone execution commands do not
   automatically recover other runs.
   Provider credentials, definitions and workflow artifacts keep their existing locations. Connected commands use
   server state; standalone commands use file state. Existing database-backed histories are not migrated or mutated.

## Consequences

- Database schema/search changes have one engine to implement and qualify. Runtime releases stop carrying SQLite
  native assets; other native dependencies, including optional embedding support, are separate concerns.
- Database-backed operation loses the zero-server setup. Operators need a PostgreSQL service, credentials, backups
  and a major-version upgrade procedure. Platform guidance and `init`/`doctor` checks reduce, but do not erase, that cost.
- Storage integration tests need real PostgreSQL. Existing domain fakes remain useful for unit tests; SQLite cannot
  stand in for PostgreSQL behavior after removal. Reuse disposable PostgreSQL test infrastructure.
- Optional pgvector remains an installation/upgrade consideration only for operators enabling hybrid search. It adds
  an extension inside PostgreSQL, not a second database service.
- File-backed records still require separate preservation and backup. Removing SQLite is not a single-backup-target claim.
- Standalone execution rewrites its checkpoint on each commit. This trades whole-document I/O for no database or
  native storage dependency at the project's one-host scale. Preserve atomic task/execution creation, conditional
  updates, restart state and cross-process controls in file contract tests. Atomic replacement alone makes no
  promise about survival of a power failure.

## Alternatives Considered

- **Keep both engines:** preserves zero-server installation but retains the maintenance surface being removed.
- **Change the default only:** smaller immediate edit, but does not remove either backend or its verification burden.
- **Require containerized PostgreSQL:** simplifies one provisioning recipe but adds container tooling to native setups.
- **Require pgvector everywhere:** unnecessary for built-in PostgreSQL full-text search; makes optional search a setup dependency.
- **Remove semantic search:** discards working functionality without being necessary to make vector installation optional.
- **Move every file store into SQL:** expands the change into conversation, memory and configuration persistence without
  being needed to remove SQLite. Keep this a separate product decision.

## Implementation Notes

Extend existing `init` and `doctor` flows for connection setup and readiness. They must remain usable before the
database is configured; help/version and database-independent commands must not require a database. Administrative
installation/provisioning is explicit and separate from the runtime role. Preserve the normal config loader's authority.

Provide a separate bounded offline converter from the authoritative SQLite shape shared by released `v0.26.1`
(`ef24b3302e936c4ff6183158da8462b866dbd7d2`) and `v0.26.2` into the current 0.27 PostgreSQL schema. The pinned
manifest comes from v0.26.1; v0.26.2 made no SQLite storage change. Compatible in-flight SQLite stores must match that
supported source shape; unknown shapes refuse. Stop writes, take a consistent SQLite backup including committed WAL
data and preserve canonical files. Import only into a freshly bootstrapped target with no
application records, preserving identities, values, ordering, stored principals and relationships. Verify counts,
normalized values and integrity before committing the import transaction; failure must leave no partial records.
Refuse populated targets and repeat imports; there is no merge/overwrite mode. Keep source data untouched and rebuild
derived indexes from canonical files. Starting fresh is explicit; configuring a URL transfers no data.

The converter uses Python 3's standard-library SQLite support and the PostgreSQL `psql` client, outside production
dependencies. Its target uses inherited libpq environment/service/passfile settings for the database and runtime role
bootstrapped by doctor, preserving the existing TLS/loopback posture; it does not resolve DartClaw named credentials.
It consumes the existing PostgreSQL schema bootstrap authority instead of owning another copy of its
DDL. Keep the tool and bounded source fixture in the 0.27 source checkout; binary archives do not contain them. Treat
stored text only as data, never SQL or shell instructions. Keep passwords and record contents out of diagnostics and
process arguments. Retain backups and document rollback before accepting new PostgreSQL writes; do not promise
lossless rollback after new writes or introduce ongoing synchronization.

Remove SQLite-specific configuration/defaults, wiring, schema/search/vector implementations, dependencies, build hooks
and release assets together. Standalone workflows use the file adapters; maintenance entry points, examples, test fixtures,
generated configuration schema and the existing SQLite-specific lexical-search name in the scope inventory.

Acceptance must demonstrate both packaged standalone CLI paths without PostgreSQL or a database URL, including
execution, reopened status, pause/resume and transaction rollback. Server acceptance demonstrates fresh native setup
without a container engine or pgvector, ordinary lexical search,
optional hybrid behavior with pgvector, database failure diagnostics, serve/standalone/rebuild paths and restoration
of both database and file-backed state. Verify runtime dependency and release-asset absence of SQLite. Do not claim
unexecuted tests/platform checks or use SQLite to obtain a green storage test result.

The existing PostgreSQL 14+ support floor remains. Qualify concrete native macOS/Linux/Windows installation and
service recipes as implementation proofs, with optional pgvector setup separate. The 0.27 storage story consumes
the integrated workspace/search/temporary-retention behavior and precedes final integrated qualification. Rerun
affected storage, Q/W, platform and release gates against the PostgreSQL-only candidate; prior dual-engine evidence
is historical. Subsequent schema changes must use the released PostgreSQL-only baseline.

## Project Compliance

Applies PRODUCT's one-maintainer/prototype scope and smallest-sufficient-change rule by removing one production engine.
Preserves ADR-054's single authorities for configuration, schema validation and execution policy. Retains ADR-002's
file-backed authorities and ADR-055's independent container-isolation policy.

## References

- [ADR-045: dual database support](045-pluggable-database-backend.md)
- [ADR-048: SQLite release packaging](048-release-builds-dart-build-bundled-sqlite.md)
- [ADR-050: native hybrid search](050-native-hybrid-search.md)
- [ADR-002: file-based storage](002-file-based-storage.md)
- [ADR-054: one authority per concern](054-model-first-delegation-and-one-authority-per-concern.md)
- [ADR-055: container isolation posture](055-container-by-default-posture.md)
- [ADR-059: doctor preserves config refusals](059-doctor-preserves-config-load-refusals.md)
- [Product scope](../PRODUCT.md)
- [PostgreSQL operations and storage inventory](../../docs/guide/postgresql.md)
- [Current backend selection](../../packages/dartclaw_core/lib/src/storage/database_backend_selection.dart)
- [Runtime wiring](../../packages/dartclaw_runtime/lib/src/runtime/storage_wiring.dart)
- [Existing PostgreSQL test provisioning](../tools/postgres_contract.sh)
