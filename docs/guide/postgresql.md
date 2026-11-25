# PostgreSQL

PostgreSQL 14 or newer is DartClaw's server database. Standalone workflows use local files and do not require it.
A server installation uses PostgreSQL's built-in
full-text search and needs neither pgvector nor an embedding provider. Hybrid search is an explicit opt-in that adds
both prerequisites.

PostgreSQL is operated separately from DartClaw. A native service is the default setup on macOS, Linux, and Windows;
a managed service or a container remains an operator choice. The Homebrew formula installs `postgresql@18` as a
recommended dependency and `dartclaw init` may start it once; DartClaw does not bundle, supervise, or upgrade the
database server.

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

Rerunning is safe. Existing objects are detected and kept, a `dartclaw` role with a stored connection is reused with
its password unchanged, and objects created by a run that then fails are dropped again. `init` refuses, naming the
object, when the role exists with elevated attributes or the database or schema belongs to another role. When the
role exists but the instance has lost its stored connection, for example after deleting `~/.dartclaw`, `init`
refuses rather than resetting the password silently; rerun with `--reset-database-password` to give the role a new
password and store it.

`--no-provision-database` skips provisioning and writes `database.url: ${DARTCLAW_DATABASE_URL}` as before;
`--provision-database` provisions even when a database reference is already configured. On Debian or Ubuntu the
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

Run `dartclaw init` to provision the database or record the connection reference as part of initial setup. It reports
missing, unreachable, authentication, TLS-posture, version, permission, and schema failures separately. When it
provisioned the database in that run, it also bootstraps the empty schema.

After manual provisioning, bootstrap an empty current schema:

```bash
dartclaw doctor
dartclaw doctor --fix
dartclaw doctor
```

`doctor --fix` uses the same `PostgresSchemaGate` as the runtime and may create DartClaw's objects only when the
application namespace is empty. It never creates a server, database, role, or extension, never resets a populated
schema, and never needs the administrator credential; only `init`'s provisioning step uses one. A compatible current schema is left unchanged; a partial,
foreign, or incompatible schema refuses.

Help, version, init, configuration validation, and other database-independent commands remain available when
PostgreSQL is absent. Database-backed commands fail closed without a SQLite fallback. Stop the server before running
one-shot database clients such as `dartclaw rebuild-index` or `dartclaw cleanup`.

## Search and Language

`search.backend: lexical` uses PostgreSQL full-text search for memory, conversations, and knowledge-graph facts. It
requires no vector extension, model download, or embedding call. `database.fts_language` selects one PostgreSQL text
search configuration for the deployment. After changing it, restart and run `dartclaw rebuild-index` so stored memory
and conversation projections use the new language.

`search.backend: hybrid` extends those lexical results with pgvector and the selected embedding provider. It does not
replace lexical search. See [Search & Memory](search.md) for provider configuration and recovery behavior.

## Back Up and Restore

The PostgreSQL database and canonical files are separate authorities and must be preserved separately.
Stop DartClaw before capturing both so the database and file archive describe one stopped state. Set `instance_dir`
to the effective `data_dir` from your config if it differs from the default shown here.
These commands expect `DARTCLAW_DATABASE_URL` to point at the configured database. If the runtime uses
`database.credential`, set it to an equivalent libpq URL for these commands.

```bash
instance_dir="${DARTCLAW_HOME:-$HOME/.dartclaw}"
pg_dump --format=custom --file=dartclaw.dump "$DARTCLAW_DATABASE_URL"
backup_entries=(dartclaw.yaml workspace sessions)
for optional in agents projects.json credentials; do
  if [ -e "$instance_dir/$optional" ]; then backup_entries+=("$optional"); fi
done
tar -C "$instance_dir" -czf dartclaw-files.tar.gz "${backup_entries[@]}"
```

The optional `agents/` directory holds managed identity markers, agent behavior, and eligible personal memory. Treat
the credential archive as sensitive. Audit and usage logs are optional retention targets; `turn_state.json` and
webhook deduplication state are instance-local. Derived lexical and vector rows can be rebuilt and do not replace the
canonical memory and session files.

Restore into an empty compatible deployment while DartClaw is stopped:

```bash
instance_dir="${DARTCLAW_HOME:-$HOME/.dartclaw}"
pg_restore --clean --if-exists --dbname="$DARTCLAW_DATABASE_URL" dartclaw.dump
mkdir -p "$instance_dir"
tar -C "$instance_dir" -xzf dartclaw-files.tar.gz
dartclaw doctor
dartclaw rebuild-index
```

Set `instance_dir` to the intended effective `data_dir` on the restore host. Restore into an empty instance directory;
the relative archive layout keeps managed agent homes under that directory even when its absolute path changes. Retained
sessions can still carry the old absolute workspace binding; create a new conversation for work in a relocated managed
home. Verify both the database and canonical-file restore before serving traffic.

## Move a 0.26.2 SQLite Installation

The transition utility supports the authoritative SQLite shape shipped by v0.26.2. That shape is unchanged from
v0.26.1, which supplied the pinned manifest at commit `ef24b3302e936c4ff6183158da8462b866dbd7d2`; snapshots
from either release are accepted. This is an offline, one-shot import into an empty current PostgreSQL schema, not
synchronization, merge, upsert, overwrite, or reverse migration.

1. Stop the v0.26.2 DartClaw process and keep it stopped. The same procedure applies to v0.26.1.
2. From the old installation's effective `data_dir`, back up **`dartclaw.db`** with SQLite's backup command. This
   produces one consistent snapshot including committed WAL data; copying only the main file can lose it. Keep the
   snapshot outside the instance directory and verify the result is `ok`:

   ```bash
   sqlite3 "/path/to/old/data_dir/dartclaw.db" ".backup 'dartclaw-v0.26.2.db'"
   sqlite3 dartclaw-v0.26.2.db 'PRAGMA integrity_check;'
   ```

   The old `search.db` and `vectors.db` are derived indexes, not inputs to this importer. It refuses a snapshot with
   `-wal`, `-shm`, or journal sidecars.
3. Back up `sessions/`, `workspace/`, configuration, projects, credentials, any retained `agents/` homes, and logs you
   need separately. The database importer never copies or changes canonical files.
4. Use the 0.27 source checkout matching the new binary for `dev/tools/migrate_sqlite_to_postgres.py` and its adjacent
   pinned manifest; release binary archives do not contain the utility. Install/provision PostgreSQL, add exactly one
   `database.url` or `database.credential` to the existing config, and remove any `database.backend: sqlite` setting.
   Keep the same effective `data_dir` and config path for `doctor`, rebuild, and serve. Run `dartclaw doctor --fix`
   with the new binary. Do not start the server against the target; it must have the current schema and no application
   rows.
5. Export libpq settings for that **same database, role, and schema**. The importer inherits `PGHOST`, `PGPORT`,
   `PGDATABASE`, `PGUSER`, `PGOPTIONS`, and the normal service/passfile/TLS/password mechanisms. It accepts no target
   URL argument.
   Confirm the libpq target with `psql -XAtqc 'SELECT current_database(), current_user, current_schema()'` before
   importing. The importer does not read DartClaw's `database.url` or named credential.
6. From the 0.27 source checkout, run the importer and keep its table-count receipt:

   ```bash
   python3 dev/tools/migrate_sqlite_to_postgres.py /path/to/dartclaw-v0.26.2.db
   ```

7. For configured named agents, 0.27 creates new managed homes under `agents/<id>/workspace`; it does not copy the
   owner's files or memory into them. If selected content should move, run `dartclaw init --launch skip` against the
   updated config to prepare marked homes, review any config edits, then copy only the selected files while stopped.
   Do not copy an `identity.json` marker. See [Workspace](workspace.md#owner-and-named-agent-workspaces).
8. Run `dartclaw doctor`, then `dartclaw rebuild-index`. The importer intentionally excludes derived lexical and
   vector tables; those rebuild from the preserved canonical files, including any deliberately copied agent memory.
9. Start DartClaw, run an operator smoke check, and take a new PostgreSQL-plus-files backup before retiring the old
   installation. Retained conversations with an obsolete workspace binding remain readable but need a new conversation
   for further work in a managed home.

The importer verifies the exact source manifest, target compatibility and emptiness, row values and counts,
constraints, relationships, and the next knowledge-fact identity inside one transaction. Failure rolls back the
target and leaves the supplied snapshot and canonical files unchanged. Unsupported, ambiguous, populated, repeated,
or concurrently active targets refuse. Success prints `Migration completed.`, one `<table>: <n> rows` line for each
of the ten authoritative tables, and a reminder to rebuild from the separately backed-up canonical files. Refusals
use `Migration refused [<safe-class>]` and do not print credentials or record content.

Retain the old binary, configuration, SQLite snapshot, and canonical-file backup until the new deployment is
accepted. Rolling back to them is safe only before any new PostgreSQL writes are accepted. After new writes, there is
no supported reverse conversion or lossless rollback. Choosing a fresh start is explicit: bootstrap an empty target,
skip the importer, and accept that the old relational records do not move.

## Failure Reference

| Failure | Response |
|---|---|
| Connection reference is missing | Rerun `dartclaw init --provision-database`, or add exactly one `database.url` or `database.credential`; database-independent commands remain available |
| `init` finds no local PostgreSQL socket | Start the server, set `PGHOST`/`PGPORT`, or set `DARTCLAW_DATABASE_ADMIN_URL` |
| `init` reports role `dartclaw` already exists without a stored connection | Rerun with `--reset-database-password`, or store the existing URL with `dartclaw secrets set dartclaw-postgres --type api-key` |
| `init` reports SQLSTATE `42501` | The administrator may not create roles or databases; use a superuser connection or provision manually |
| PostgreSQL is unreachable | Restore the native service, network, DNS, or credentials, then rerun `dartclaw doctor` |
| Runtime role is a superuser | Re-provision a restricted login; the warning does not grant permission to use an administrator credential at runtime |
| Runtime role lacks schema permissions | Make it owner of its application schema; do not grant superuser, role-creation, database-creation, or extension-creation rights |
| Server is older than PostgreSQL 14 | Upgrade the server/cluster before using DartClaw |
| Schema compatibility is refused | Preserve a backup, then use an empty current schema or restore a backup made by the same schema epoch |
| A second server reports the advisory lock is held | Stop the competing process or use a separate database |
| Hybrid reports pgvector unavailable | Have an administrator install `vector` in `public`; lexical mode does not require it |
| Vector recovery remains incomplete | Repair the embedding provider, stop DartClaw, and rerun `dartclaw rebuild-index`; lexical search remains available |
