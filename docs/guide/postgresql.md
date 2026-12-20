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

For an existing 0.30 installation, [back up the database and canonical files](#back-up-and-restore), then start
0.31 with `dartclaw serve`. Startup adds the nullable Dreaming run details and graph publication witness in one
transaction and validates the resulting schema. Existing job runs and facts keep their values and permissions.
If startup stops during the transition, retry it with the same database and data directory. A rolled-back attempt
leaves the exact 0.30 schema. The next start applies the transition or opens the current schema. A schema missing
just one of those columns is unsupported. Restore a compatible backup before retrying against that database.
The offline `rebuild-index` command can apply this same upgrade. Back up before running it with the new binary.
On an existing database, `doctor` (including `--fix`), `sessions cleanup` and offline `workflow status` only validate
the schema when they open it. A missing, unvalidated or incorrectly targeted task foreign key, or a changed
delete rule, blocks both upgrade and reopening. Restore an intact backup before retrying.
Upgrade earlier databases with a 0.30.x build first, following that release's upgrade instructions.

The old Google Chat space history remains inspectable. New thread conversations start without that unassigned
history. Existing bindings remain available within their ordinary access and expiry rules. Older work without an
established origin remains inspectable and cannot be started or resumed. The index rebuild excludes automatic
observations whose audience cannot be established. Their originals and previously approved records stay on disk.

Help, version, init, configuration validation, and other database-independent commands remain available when
PostgreSQL is absent. Database-backed commands fail closed without a SQLite fallback. Stop the server before running
one-shot database clients such as `dartclaw rebuild-index` or `dartclaw sessions cleanup`.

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
for optional in agents projects.json thread-bindings.json credentials kv.json; do
  if [ -e "$instance_dir/$optional" ]; then backup_entries+=("$optional"); fi
done
tar -C "$instance_dir" -czf dartclaw-files.tar.gz "${backup_entries[@]}"
```

The optional `agents/` directory holds managed identity markers, agent behavior, and eligible personal memory. Treat
the credential archive as sensitive. Audit and usage logs are optional retention targets; `turn_state.json` and
webhook deduplication state are instance-local. Derived lexical and vector rows can be rebuilt and do not replace the
canonical memory and session files. Keep each workspace’s hidden `.dartclaw-memory-corpus.json` with its private
review receipts. Keep `kv.json` to preserve daily usage totals and warning state. Restore `sessions/.session_keys.json`
with its matching session directories. A corrupt register blocks keyed writes and session deletion.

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

## Upgrade from a SQLite Installation

DartClaw 0.26.x and earlier kept their records in SQLite. Moving to PostgreSQL is a fresh start: tasks, turns,
workflow runs, knowledge-graph facts and the other database records do not move, while the canonical files do.

1. Stop the old DartClaw process and keep it stopped.
2. Back up `sessions/`, `workspace/`, configuration, projects, credentials, any retained `agents/` homes, and logs you
   need. Keep the old binary and `dartclaw.db` with them until the new deployment is accepted.
3. To keep the knowledge-graph facts for reference, export them while the old store is still in place. Nothing imports
   this file back:

   ```bash
   sqlite3 -header -csv "/path/to/old/data_dir/dartclaw.db" 'SELECT * FROM kg_facts;' > kg_facts.csv
   ```

4. Install and provision PostgreSQL, add exactly one `database.url` or `database.credential` to the existing config,
   and remove any `database.backend: sqlite` setting. Keep the same effective `data_dir` and config path, then run
   `dartclaw doctor --fix` with the new binary to bootstrap the empty schema.
5. For configured named agents, DartClaw creates new managed homes under `agents/<id>/workspace`; it does not copy the
   owner's files or memory into them. If selected content should move, run `dartclaw init --launch skip` against the
   updated config to prepare marked homes, review any config edits, then copy only the selected files while stopped.
   Do not copy an `identity.json` marker. See [Workspace](workspace.md#owner-and-named-agent-workspaces).
6. Run `dartclaw doctor`, then `dartclaw rebuild-index`, which rebuilds the lexical and vector indexes from the
   preserved canonical files.
7. Start DartClaw, run a smoke check, and take a new PostgreSQL-plus-files backup before retiring the old
   installation. Retained conversations with an obsolete workspace binding remain readable but need a new
   conversation for further work in a managed home.

Rolling back to the old binary, configuration and `dartclaw.db` is safe only before PostgreSQL accepts new writes;
there is no reverse conversion.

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
