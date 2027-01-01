# PostgreSQL

PostgreSQL 14 or newer is DartClaw's server database. Standalone workflows use local files and do not require it.
A server installation uses PostgreSQL's built-in
full-text search and needs neither pgvector nor an embedding provider. Hybrid search is an explicit opt-in that adds
both prerequisites.

PostgreSQL is operated separately from DartClaw. A native service is the default setup on macOS, Linux, and Windows;
a managed service or a container remains an operator choice. The Homebrew formula installs `postgresql@18` as a
recommended dependency and `dartclaw init` may start it once; DartClaw does not bundle, supervise, or upgrade the
database server.

## Fresh installation for 0.33

Use a separate instance directory and database for 0.33. Keep the 0.31 binary, its instance files and its
database together for rollback. There is no in-place conversion of the earlier installation.

Let `dartclaw init --provision-database` provision a fresh server, or place the configuration in a fresh root,
point it at a manually provisioned empty application schema, run `dartclaw doctor --fix`, then run `dartclaw init`
again before starting the server. Both use the restricted
runtime role to create the tables, indexes and single epoch-2 identity row in one transaction. For hybrid search,
have the administrator install pgvector in `public` first. Lexical search needs plain PostgreSQL only.
Fresh provisioning refuses an existing role or database before changing passwords or grants. Use a separate
PostgreSQL service or create a distinct role and database manually. On an existing pair, rotate the password
through PostgreSQL and update the named credential before repeating setup.

### What each store holds

| Store | Authoritative content |
|---|---|
| PostgreSQL | Durable sessions, routes, messages, queues, attempts, branch membership, conversation artifacts, attachment manifests and grants. Tasks, workflows, schedules, usage, thread bindings, webhook claims, turn recovery, server KV, facts and evidence also live here. |
| `<data_dir>/.dartclaw-installation` | Owner-only identity paired with the database. Keep mode `0600` on POSIX. |
| `<data_dir>/attachments/` | Original attachment bytes in UUID files. Include the volume’s hidden marker. Use `0700` for directories and `0600` for files on POSIX. |
| Workspaces and project files | Owner and agent memory, wiki, inbox, behavior, identity markers, hidden manifests and journals, working trees, workflow definitions and file artifacts. |
| Operator files | Configuration, credentials, project registry, pending schedule changes and protected audit logs. |

Capture these stores together with the writer stopped. Restore the same installation at a common recovery point.
The database and both markers identify the installation even if the host or connection credentials change.
Conversations reopen without a `sessions/` tree or local KV. A search rebuild needs the original documents and
eligible database records. Search hits cannot replace either source.

Temporary conversation text and uploads stay in process memory and disappear at restart.
Standalone workflow execution uses the separate `standalone/` checkpoint and files, even with no database URL.

If the directory is offline or belongs to another installation, restore the matching volume before retrying an
upload or opening a file. History and export can still list its metadata. Restore a missing or damaged file from
the same backup. Recovery verifies interrupted writes and removals against their recorded IDs. An uncertain
operation keeps its file reserved until the outcome can be proven. A branch or pending request can retain bytes
after a conversation is cleared.

If setup rolls back and the stores are still fresh, repeat explicit setup. If PostgreSQL committed before the file
appeared, preserve both stores and restore a matching backup or initialize another fresh pair. A repeated setup
refuses a missing or mismatched marker on a populated database. Stop the server before enforcing cleanup or
rebuilding indexes. Status and cleanup previews can inspect a matching pair with a live writer.

## Install a Native Service

Use an existing PostgreSQL 14+ installation when one is already available. Confirm the server, not only the client,
is new enough:

```sql
SHOW server_version;
```

### macOS with Homebrew

The `dartclaw` formula installs `postgresql@18` as a recommended dependency, and `dartclaw init` offers to start it
with `brew services start postgresql@18` when no local server answers. To install or start it yourself:

```bash
brew install postgresql@18
brew services start postgresql@18
"$(brew --prefix postgresql@18)/bin/pg_isready"
```

Homebrew runs the service as the signed-in user, and launchd keeps it running across restarts; DartClaw never stops
or supervises it. The versioned formulae are keg-only: add `$(brew --prefix postgresql@18)/bin` to `PATH` if `psql`
is not found. Pass `--without-postgresql@18` to `brew install` when DartClaw will use another server.

### Debian or Ubuntu

Install a PostgreSQL 14+ package from the distribution or the PostgreSQL Apt repository, then enable the native
service:

```bash
sudo apt-get update
sudo apt-get install postgresql postgresql-client
sudo systemctl enable --now postgresql
sudo -u postgres pg_isready
```

Run `sudo -u postgres psql -tAc 'SHOW server_version'` and upgrade the cluster if it reports a version below 14.

### Windows x64

Install a current PostgreSQL release with the EnterpriseDB installer or WinGet. This example selects PostgreSQL 17:

```powershell
winget install --exact --id PostgreSQL.PostgreSQL.17
Get-Service 'postgresql*'
Start-Service (Get-Service 'postgresql*' | Select-Object -First 1).Name
```

Run SQL through the installed **SQL Shell (psql)**. The installer-created Windows service owns the server lifecycle;
DartClaw does not need a container engine.

## Provision the Database

Provisioning is separate from runtime use: an administrator creates one restricted login, a database it owns and the
`dartclaw` schema, and DartClaw connects as that login from then on. `dartclaw init` does this for you when it can
reach the server as an administrator; otherwise run the statements under
[Provision Manually](#provision-manually-as-an-administrator).

### With `dartclaw init`

On a server installation with no `database.url` or `database.credential` configured and `DARTCLAW_DATABASE_URL`
unset, `dartclaw init` provisions the database before it writes any file:

1. It opens one administrator connection: `DARTCLAW_DATABASE_ADMIN_URL` when set, otherwise the local server's Unix
   socket as your OS user, which is the access a Homebrew install gives you (`psql postgres` works). `PGHOST` (a
   socket directory), `PGPORT` and `PGUSER` override the socket defaults (`/tmp` or `/var/run/postgresql`, port 5432)
   as they do for `psql`. The administrator URL is held under the same [TLS rules](#connection-security) as the
   runtime URL.
2. It refuses a server older than PostgreSQL 14, then creates the same objects as the manual statements below: a
   `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION` login role `dartclaw` with a generated 32-character password,
   the `dartclaw` database it owns, the `dartclaw` schema it owns, and `REVOKE CREATE ON SCHEMA public FROM PUBLIC`.
   The password is sent as a SCRAM-SHA-256 verifier computed by DartClaw, so the plaintext never reaches the server
   or its log.
3. It stores the runtime URL as the named credential `dartclaw-postgres` (`<data_dir>/credentials/named/`, owner-only)
   and writes `database.credential: dartclaw-postgres`. For a socket administrator connection the runtime URL is
   `127.0.0.1:<port>` with `sslmode=disable`; for an administrator URL it keeps that URL's host, port and `sslmode`.
4. Its verification step bootstraps the empty application schema through the runtime role, so no `doctor --fix`
   step follows.

The administrator connection is closed when provisioning ends and is never written to the config, the credential
store or a log. Interactively, `init` asks before provisioning. When no local socket answers and a Homebrew `postgresql@<major>`
(14 or newer) is installed, it offers to start the newest one with `brew services start` and waits up to 30 seconds
for `pg_isready`; it starts the server once and hands it to the OS service manager. Otherwise it asks for an
administrator URL through a masked prompt, and an empty answer keeps the manual path. Non-interactively, a failure
stops `init` before anything is written, naming the `brew services start` command when a stopped Homebrew server is
installed; `init` never starts a service without asking.

```bash
# Scripted install against a server reached over TCP; the variable is read once and not stored.
DARTCLAW_DATABASE_ADMIN_URL='postgresql://postgres:<admin-password>@127.0.0.1:5432/postgres?sslmode=disable' \
  dartclaw init --non-interactive --provider claude --auth-claude oauth --model-claude sonnet
```

`--no-provision-database` records `database.url: ${DARTCLAW_DATABASE_URL}` for manual provisioning.
Use `dartclaw init --no-provision-database --launch skip` in a fresh root. If you have already exported
`DARTCLAW_DATABASE_URL`, setup checks that the application schema is empty before writing the configuration.
While the variable is unset, setup connects to nothing and you can rerun it to change other settings.
Set the runtime URL and run `dartclaw doctor --fix` to initialize the schema and installation marker. Then run
`dartclaw init` again before starting the server. It finishes the setup with the workspace, `ONBOARDING.md` and the
channel steps, and is refused while the server runs.
Save the configuration as `dartclaw.yaml` directly in the instance root, or anywhere outside it under any name.

On Debian or Ubuntu the
`postgres` superuser authenticates by peer only, and an EDB install on Windows uses a password: pass that
administrator as `DARTCLAW_DATABASE_ADMIN_URL`, or provision manually. A managed service whose administrator
cannot create roles or databases fails with SQLSTATE `42501`; provision it manually.

### Provision Manually as an Administrator

Connect as a PostgreSQL administrator and create one restricted login plus its database:

```sql
CREATE ROLE dartclaw
  LOGIN
  PASSWORD '<replace-with-a-generated-password>'
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOREPLICATION;
CREATE DATABASE dartclaw OWNER dartclaw;
```

Reconnect to the new `dartclaw` database as the administrator, then create the role-owned application namespace:

```sql
CREATE SCHEMA IF NOT EXISTS dartclaw AUTHORIZATION dartclaw;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
```

The default PostgreSQL search path checks the schema named for the connected role before `public`, so the `dartclaw`
role uses its own namespace. The runtime role owns and updates DartClaw's application objects, but cannot create
databases, roles, or extensions. Keep the administrator credential out of `dartclaw.yaml`.

For explicit `search.backend: hybrid` only, the administrator also installs pgvector in `public`:

```sql
CREATE EXTENSION vector WITH SCHEMA public;
GRANT USAGE ON SCHEMA public TO dartclaw;
```

Lexical mode never probes or requires this extension. If hybrid mode cannot use `public.vector`, startup refuses with
remediation instead of silently dropping semantic search.

Managed services may replace these statements with provider controls. Preserve the same result: one database, a
non-superuser runtime role that owns its application namespace, and optional pgvector provisioned by an administrator.

## Configure the Connection

`dartclaw init` writes the reference itself when it provisions. After manual provisioning, supply exactly one
connection reference. An environment-substituted URL is the usual choice:

```yaml
database:
  url: ${DARTCLAW_DATABASE_URL}
  pool_size: 5
  fts_language: english

search:
  backend: lexical
```

```bash
export DARTCLAW_DATABASE_URL='postgresql://dartclaw:<password>@127.0.0.1:5432/dartclaw?sslmode=disable'
```

Alternatively, save the URL as a named generic credential and reference its name:

```bash
dartclaw secrets set dartclaw-postgres --type api-key
```

```yaml
database:
  credential: dartclaw-postgres
  pool_size: 5
  fts_language: english
```

`url` and `credential` are mutually exclusive. A persisted URL containing an inline password is refused.
`pool_size` defaults to 5 and `fts_language` defaults to `english`; Swedish deployments can select `swedish`.
Every `database.*` setting requires a restart. `dartclaw config` masks the URL and resolved credential value while
leaving the credential name visible.

`database.backend` has been removed because there is no engine choice. During the 0.27 transition only, the exact
legacy value `database.backend: postgres` is accepted with removal guidance and ignored. `sqlite` and every other
engine value refuse. Similarly, `search.backend: fts5` is accepted only as a transition spelling for `lexical`; new
configuration uses `lexical` or explicit `hybrid`.

For environment delivery, see [Deployment](deployment.md#secrets-and-the-service-unit). For the complete field list,
see [Configuration](configuration.md).

## Connection Security

The connection is trusted host-side egress. Agent tools cannot choose its destination or send SQL through it.
DartClaw evaluates the connection posture before opening a socket or pool:

| Destination and setting | Result |
|---|---|
| Non-loopback, `sslmode` omitted | Full certificate and hostname verification (`verify-full`) |
| Non-loopback, `verify-full` | Full certificate and hostname verification |
| Non-loopback, `verify-ca` | Upgraded to `verify-full` |
| Non-loopback, `require` | Encrypted without certificate identity verification; `verify-full` is recommended |
| Non-loopback, `disable` | Refused |
| Literal loopback, `sslmode` omitted | Driver default `require` |
| Literal loopback, `disable` | Allowed for a local server without TLS |

The loopback exception covers only `localhost`, `127.0.0.1`, and `::1`. DartClaw uses the platform trust store and
does not load a custom CA bundle. Diagnostics and audit records never expose the resolved URL, password, or stored
records.

## Initialize and Check Readiness

Probe `GET /health` before routing work. HTTP 200 confirms the process answers.
Check `storage.ready` for writer readiness. The probe skips daily usage so it can
answer without waiting for SQL. If ownership is uncertain it still returns 200 with
`"storage": {"ready": false, "reason": "ownership_unverified"}`. The public response omits connection details.

Ordinary HTTP, MCP and webhook requests receive HTTP 503 with `Retry-After: 1` during recovery.
Retry a refused webhook with the same delivery ID. Channel intake, job fires and external dispatch stop.
An interrupted write can have an unknown outcome. Check its recorded result before considering a retry.

DartClaw has ten minutes from detection to regain the lock, validate the installation, reconcile interrupted
operations and confirm ownership. A competing writer, incompatible stores or deadline expiry ends the
server with exit code 1. Stop or isolate any other host, check the database and matching instance backup,
then restart once ownership is safe. See the [failure reference](#failure-reference).

### Channel delivery evidence

The server restores thread bindings and admitted event IDs from the database. Keep the matching
workspace and attachment volume. If the agent acknowledged messages during a pause, verify access and send
`/resume` in an authorized conversation. A different agent, development grant or Reader can disqualify an original.

When a completed revision has no visible reply, check the operation before repeating any work. From a restricted
operator connection, list the IDs, route fingerprints and dispatch revisions without reading conversation text.

```sql
SELECT id, target, phase, revision, receipt FROM channel_claims
WHERE phase IN ('sending', 'uncertain', 'confirmed', 'rejected', 'unsent');
```

A confirmed part has its own native receipt. A protocol refusal records a rejection. An unanswered request remains
uncertain after writer recovery. Match the ID and target to independent receiver evidence. A timeout or missing
acknowledgement cannot rule out a late post. Keep that operation blocked until its outcome is known. A proven
unsent part needs evidence excluding late completion and fresh route checks before dispatch. Settlement itself
never posts a message. The task status records the revision independently of these outcomes.

### Serving and offline commands

1. [Initialize once](#fresh-installation-for-033) with provisioning `init`, or with `doctor --fix` in a fresh root
   followed by `init`.
2. Run `dartclaw doctor` against the effective configuration. Check the database, schema and installation identity
   before starting `dartclaw serve`. If verification fails, preserve the stores and restore a matching set.
3. At startup and after loss of ownership, the writer locks its PostgreSQL session, checks the version, schema
   and installation, reconciles interrupted operations and checks the lock again. Wait for readiness before
   routing traffic. An unresolved send blocks conflicting sends even once unrelated work resumes.

`dartclaw status`, `dartclaw doctor` and `dartclaw sessions cleanup --dry-run` inspect storage read-only.
Stop the server before enforcing cleanup or running `dartclaw rebuild-index`. Both require the serving writer lock.
`dartclaw-workflow rebuild-index` follows exactly the same server maintenance rules. Standalone workflow runs and
their status checks use the local checkpoint.

## Search and Language

`search.backend: lexical` uses PostgreSQL full-text search for memory, conversations, and knowledge-graph facts. It
requires no vector extension, model download, or embedding call. `database.fts_language` selects one PostgreSQL text
search configuration for the deployment. After changing it, stop DartClaw, run `dartclaw rebuild-index`, then restart the server
so stored memory, conversation and evidence projections use the new language.

`search.backend: hybrid` extends those lexical results with pgvector and the selected embedding provider. It does not
replace lexical search. See [Search & Memory](search.md) for provider configuration and recovery behavior.

## Back Up and Restore

### Capture one stopped state

1. Drain ingress, schedulers, imports, deployment hooks and administrative writers. Stop the service and every
   maintenance process, disable automatic restarts and freeze external writers to the protected roots. Account
   for in-flight work with receiver records. Keep an independent record of operation IDs, destinations, receipts,
   manual schedule fires, deletions and revocations from capture through exclusion of the old host.
2. Run `dartclaw status --offline --restore` against the effective configuration. Save its installation and
   attachment checks, workspace identities, revisions and fingerprints and outstanding IDs in protected operator
   storage. Inspect outstanding work with [the CLI](cli-operations.md#operator-recovery). Record one recovery ID,
   timestamp, build, database identity and the inventory of matching roots. Include owner and named-agent homes,
   retired homes with retained state, hidden identity markers, canonical memory, private approval journals,
   witnesses and inverse data. Include wiki pages, inbox inputs, custom definitions, artifacts, repositories
   including unpushed work, and each external root or mounted volume. A successful Git push covers only the
   objects reachable from the pushed refs.
3. Set `instance_dir` to the effective `data_dir`. Use a protected libpq service or password file. The examples
   use a service called `dartclaw-backup` pointing at the selected database. Keep passwords out of command history.
   The database holds durable originals, grants, application KV, claims, pending work, accounting and receipts.
   Capture the matching files and database before allowing another write. For a same-version restore,
   use `pg_dump` and `pg_restore` from that PostgreSQL major. Check both tools with `--version`.
   A newer restore client can emit setup statements the destination refuses before loading any rows.

```bash
umask 077
instance_dir="${DARTCLAW_HOME:-$HOME/.dartclaw}"
pg_dump --format=custom --file=dartclaw.dump 'service=dartclaw-backup'
backup_entries=(dartclaw.yaml .dartclaw-installation attachments workspace)
for optional in agents projects.json logs credentials pending-schedule-changes.json workflows tasks gateway_token; do
  if [ -e "$instance_dir/$optional" ]; then backup_entries+=("$optional"); fi
done
tar -C "$instance_dir" -czf dartclaw-files.tar.gz "${backup_entries[@]}"
pg_restore --list dartclaw.dump > database-inventory.txt
tar -tzf dartclaw-files.tar.gz > file-inventory.txt
```

Include the effective configuration, credential references and their protected backing stores, all job and
one-shot definitions and `pending-schedule-changes.json`. Include audit partitions and the residual copies
identified in [retention inventory](configuration.md#retention-inventory). Stop standalone workers and include their checkpoints if in use.
Archive external paths and link targets separately, retaining permissions. Verify digests independently,
restore a trial copy, and compare its protected inventory and denied reads before marking the copy usable.
Keep the prior binary with its matching database, markers, attachments, configuration and roots.

### Restore in isolation

1. Exclude the former host at the database, shared mounts, network and receiver credentials. Disable delivery,
   schedules, webhooks, imports and agent intake on the replacement. Keep service management stopped. Restore the
   same binary and configuration into a separate empty environment with a compatible PostgreSQL database owned
   by the application role. Point the libpq service `dartclaw-restore` at that empty target. Restore hidden files,
   mounts and external roots at their original bindings before starting a process. Include the protected `logs/`
   directory even when empty. Without it `doctor` reports a missing layout. If logs are mounted separately,
   restore the mount and verify its ownership and permissions before continuing. A task may record an
   absolute artifact path. Open a retained artifact from its task to verify that the binding resolves.

```bash
umask 077
instance_dir="${DARTCLAW_HOME:-$HOME/.dartclaw}"
mkdir -p "$instance_dir"
tar -C "$instance_dir" -xzf dartclaw-files.tar.gz
pg_restore --exit-on-error --no-owner --dbname='service=dartclaw-restore' dartclaw.dump
dartclaw status --offline --restore
```

2. Compare the report and independent hashes with capture. Check the protected `.dartclaw-installation`
   in both roots against the original identity. Check the original workspace journals, manifests and
   `agents/<id>/identity.json` before allowing scaffolding. Compare file hashes, session IDs, lifetimes,
   grants, current keys, attempts, membership on branches, turns and receipts with independent evidence.
   An absent home, mismatched fingerprint, damaged payload or unverified interval keeps the replacement
   isolated. Restore the matching protected copy and repeat the check. Never run setup to fill gaps.
3. Before **first serve**, compare every queued, claimed and uncertain ID with external effects through
   the time of exclusion. The restored queue alone cannot establish that an action was unsent. Use
   `dartclaw status --offline --operation 'schedule:<id>'` and the [offline hold](cli-operations.md#operator-recovery)
   for each possibly sent schedule or workflow intent. Verify each hold again by ID. Keep the installation
   offline if coverage is incomplete. An early manual fire can leave no row in the snapshot. Check even
   future one-shot entries against the independent record. Remove a spent entry from restored configuration
   before timers start only when both the job ID and exact definition match. Preserve later edits and keep
   parked proposals pending approval. Hold uncertain work and its conflicts until independent evidence
   settles that effect at its original revision.
4. Replay post-capture erasures and access changes through the original owners. Match installation, stable
   target, lifetime and revision or digest first. [Withdraw Slack evidence](slack.md#correct-or-withdraw-slack-evidence)
   using the saved pre-withdrawal digest.
   Run `dartclaw evidence <locator> --expect <digest> --withdraw`, then repeat with `--purge` and that same digest
   when expiry authorizes removal.
   For session removal use the original session deletion path against the isolated host, then
   [`dartclaw sessions cleanup --enforce`](cli-reference.md#sessions-cleanup) with the server stopped. Restore current grants and membership
   without revoked entries. Check the denied identity by ID, search, attachment and export, plus a permitted
   control. Apply the same restrictions to remaining copies. If the interval from capture through exclusion
   or any decision lacks independent proof, leave the affected stores isolated.
5. Rebuild derived search from verified originals with `dartclaw rebuild-index`. Start in isolation with
   deliveries disabled. Verify liveness and storage readiness independently, compare the recovery inventory
   and check protected access, holds and sender counts before reconnecting channels, timers and users.
   Keep the evidence for the deployment walkthrough and compare measured loss and downtime to approved limits.

### Decide whether to roll back

Before the first new application write, stop and exclude the replacement, then reopen the preserved binary
with its matching roots and database only after checking the same access and delivery evidence. After any
new application write, freeze both states. Compare operation IDs, revisions, acknowledgements, external effects,
deletions and access changes. Reconcile independently confirmed outcomes through each owner before choosing one
state to reopen. Never run the old binary over the newer stores.

## Upgrade from a SQLite Installation

Keep the legacy binary, database and files together. For 0.33, [create a separate installation](#fresh-installation-for-033).
Earlier records and session files have no import path.

## Failure Reference

| Failure | Response |
|---|---|
| Connection reference is missing | Rerun `dartclaw init --provision-database`, or add exactly one `database.url` or `database.credential`; database-independent commands remain available |
| `init` finds no local PostgreSQL socket | Start the server, set `PGHOST`/`PGPORT`, or set `DARTCLAW_DATABASE_ADMIN_URL` |
| Provisioning finds an existing role or database | Preserve the existing installation. Use a new database and role for a fresh installation. |
| `init` reports SQLSTATE `42501` | The administrator may not create roles or databases; use a superuser connection or provision manually |
| PostgreSQL is unreachable | Restore the native service, network, DNS, or credentials, then rerun `dartclaw doctor` |
| Runtime role is a superuser | Re-provision a restricted login; the warning does not grant permission to use an administrator credential at runtime |
| Runtime role lacks schema permissions | Make it owner of its application schema; do not grant superuser, role-creation, database-creation, or extension-creation rights |
| Server is older than PostgreSQL 14 | Upgrade the server/cluster before using DartClaw |
| Installation verification fails | Preserve the database and files. Restore a matching set or initialize a separate fresh installation. |
| A second server reports the advisory lock is held | Stop the competing process or use a separate database |
| Hybrid reports pgvector unavailable | Have an administrator install `vector` in `public`; lexical mode does not require it |
| Vector recovery remains incomplete | Repair the embedding provider, stop DartClaw, and rerun `dartclaw rebuild-index`; lexical search remains available |
