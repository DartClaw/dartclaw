# DartClaw CLI Reference

Reference for the `dartclaw` command-line interface.

Examples in this page use `dartclaw` as the command name. If you are running from a source checkout, use `build/bin/dartclaw` after `bash dev/tools/build.sh`, or replace `dartclaw` with `dart run dartclaw_cli:dartclaw`.

Global flags:

```bash
dartclaw --version
dartclaw --config /path/to/dartclaw.yaml status
dartclaw --server localhost:4000 workflow runs
```

## Exit codes

Connected-command failures are written to stderr; stdout remains available for data and JSON output.

| Code | Meaning |
|---|---|
| `0` | Success, graceful shutdown, or a completed `status` report (including an unavailable server) |
| `1` | Other failure, declined confirmation, or failed workflow run |
| `2` | Workflow run cancelled, paused, or awaiting approval |
| `3` | Server unreachable: connection refused, network failure, or TLS handshake failure |
| `4` | Authentication refused (HTTP 401 or 403) |
| `5` | Request rejected (other HTTP 4xx) |
| `6` | Server error (HTTP 5xx) |
| `64` | Invalid command usage |
| `130` | Interrupted credential input |

Top-level command families:

- `auth`
- `runners`
- `config`
- `doctor`
- `google-auth`
- `init`
- `jobs`
- `projects`
- `rebuild-index`
- `resolve`
- `search`
- `service`
- `sessions`
- `serve`
- `setup`
- `status`
- `stop`
- `tasks`
- `token`
- `traces`
- `workflow`

## Serve and Status

### `serve`

```bash
dartclaw serve
dartclaw serve --port 3333
```

### `status`

```bash
dartclaw status
dartclaw status --operation 'schedule:ID'
dartclaw status --offline
dartclaw status --offline --restore
```

Status reads public health first. The server and harness lines report process liveness. Check the separate
storage line before admitting work. A ready server supplies authenticated session counts, budget completeness,
index and retrieval coverage, import status and unresolved IDs. Connected inspection requires administrator access.
Use `--operation owner:id` to print the safe JSON view for one ID. An unreachable authority returns unavailable.

Use `--offline` to inspect the local installation read-only without asking a running server. Add `--restore` for
a recovery inventory, or `--operation owner:id` for one restored operation. The inventory exits 1 on an
unverified workspace or attachment store. A mismatched installation also blocks cleanup and index maintenance.
Stop the server before enforcing cleanup or running `rebuild-index`. A cleanup preview can run alongside the server.

### `resolve`

```bash
dartclaw resolve --input /protected/disposition.json
```

Uses the verified local installation writer with the service stopped. Follow the [evidence format and retry
rules](cli-operations.md#operator-recovery). Check the same operation ID before retrying an ambiguous write.

### `doctor`

```bash
dartclaw doctor
dartclaw --config /path/to/dartclaw.yaml doctor --json
dartclaw doctor --fix
```

Re-runs the setup checks from the config file, with or without a running server. Each row has an id,
`pass`, `warn`, `fail`, or `skip` status, and a summary. Warnings and failures include remediation.
Exit code is `1` if any row fails, otherwise `0`.

| Row ids | Checks |
|---|---|
| `config.parse`, `config.valid` | Readable YAML and the loader's validation messages; one validity row per warning |
| `provider.<id>.binary`, `provider.<id>.credential` | Configured executable, version and the same credential check as `init` |
| `data_dir.writable`, `data_dir.layout` | Writable instance and required workspace and logs directories |
| `database.connection`, `database.schema`, `database.vector` | PostgreSQL reference/reachability/TLS/auth/version/role readiness, current or empty schema state, and pgvector readiness only when hybrid is explicit |
| `server.port` or `server.health` | Free port, or a running server's version and uptime; mismatched CLI/server versions warn |
| `secrets.literals`, `secrets.unresolvable`, `secrets.shadowed`, `secrets.orphans`, `secrets.permissions` | The same value-free findings as [`secrets audit`](#secrets-audit) |
| `channels.exposure` | [Channel exposure warnings](security.md#channel-exposure-warnings) in startup order. `warn` for exposure, `pass` when clear, and omitted when every channel is disabled or `harness.registration` fails |
| `harness.registration` | Only when it fails: a `harness.acp.agents` entry that `dartclaw serve` refuses, such as one without `runs_unguarded_on_host: true` |
| `context_research.evidence` | `warn` when an enabled inbox can ingest evidence and the default provider cannot run [toolless synthesis](context-engine.md#evidence-and-the-synthesis-provider). Omitted otherwise. |
| `slack.credentials`, `slack.auth`, `slack.scopes`, `slack.transport` | Only while `channels.slack.enabled` is true. Credential references resolve to entries (declared or stored), the bot token passes Slack's `auth.test` (an unreachable Slack warns), the token's scopes match the shipped manifests', and the transport state from a running server's `/health` (skipped without one). No row prints a token or the signing secret; see [Slack](slack.md#doctor) |
| `container.runtime`, `container.image`, `container.engine` | Runtime, existing image and supported engine architecture; `skip` while `container.enabled` is not `true`, `fail` when it is and a check does not hold. A missing default image fails here even where `serve` would build it at startup |
| `container.orphans` | Leftover owned containers, reclaimed at the next `dartclaw serve` start; `skip` without querying a runtime while `container.enabled` is not `true`, skipped for a running server, absent when no runtime answers |
| `windows.reload_mode`, `windows.git_bash` | Windows-only checks for reload mode and Git Bash; POSIX permission checks are skipped there |

`--server` probes that address instead of the local port. Health probes send no token. A missing or malformed
config skips dependent checks; a fatal loader rejection, including unknown fields, also prevents directory repairs.
Loadable validation failures remain visible while other checks run.

On a fresh 0.33 instance, `doctor --fix` can initialize the manually provisioned database and publish its
protected marker. Run `init` again before starting the server to finish the setup. Ordinary `doctor` inspects the pair. Directory repair follows successful verification.
Fresh provisioned setup refuses an existing role or database. To rotate a protected installation’s password,
change it in PostgreSQL and update the named credential.

`--fix` creates missing `workspace/` and `logs/` directories and may bootstrap DartClaw's current schema
through the configured restricted PostgreSQL role when the application namespace is empty. It does not create or
start PostgreSQL, create a database, role, namespace or extension, reset a populated schema, write YAML, change
permissions, build images, or remove containers. Fixing one row does not clear other failures.

`--json` writes one document and uses the same exit code:

```text
{version, config_path, server, checks: [{id, status, summary, detail?, remediation?, fixable, fixed?}],
 summary: {pass, warn, fail, skip}}
```

`server` is the health response when a server answers, otherwise `null`. A repaired row retains status `pass` and
adds `fixed: true`; summary counts use the four statuses. No credential values are printed.

### `stop`

```bash
dartclaw stop
```

Emergency stop against a running server: cancels every active turn and every running or queued task, and emits one
`EmergencyStopEvent` recording the caller. Requires operator/admin access — the same gate the `POST /api/emergency-stop`
endpoint applies. Tasks already in review or a terminal state are left for manual resolution.

## Auth

Stores provider subscription credentials for this DartClaw instance, in DartClaw's own credential stores under
`<data_dir>/credentials/`. Your personal `~/.claude` and `~/.codex` logins are never read, written, or migrated. Both
subcommands refuse positional arguments: a credential passed on a command line is recorded in shell history and visible
in the process list.

The store is derived from `data_dir`, so both subcommands must address the same instance the server reads. Pass the
global `--config` for the instance's YAML, and `--data-dir` whenever `serve` is started with a `--data-dir` that
overrides the YAML value – otherwise the credential lands in a store the server never opens.

```bash
dartclaw --config /etc/dartclaw/dartclaw.yaml auth claude --data-dir /var/lib/dartclaw
```

### `auth claude`

```bash
claude setup-token            # issue the token with the vendor CLI
dartclaw auth claude          # then hand it to DartClaw
```

Reads a `setup-token` from stdin only – a masked prompt on a terminal, showing one `*` per typed character and never the
value, or a piped value. Interrupting the prompt with Ctrl-C restores your terminal, stores nothing, and exits `130`.
Writes the token to `<data_dir>/credentials/claude/setup-token.json` (owner-only, atomically) and reports the derived
renewal date. Re-run both commands to renew.

### `auth codex`

```bash
dartclaw auth codex
```

Runs `codex login` with `CODEX_HOME` pointed at `<data_dir>/credentials/codex/`, so the vendor CLI writes its
credential into DartClaw's dedicated store instead of your own. The binary is `providers.codex.executable` when that is
configured, so a non-PATH Codex is signed in with the same binary that runs the turns. The vendor CLI owns the
credential and its refresh; DartClaw writes nothing itself. Re-run when the refresh token goes stale – re-running while
already signed in is not an error; it reports that the existing credential was left in place and exits `0`.

See [Security § Setting Up Subscription Authentication](security.md#setting-up-subscription-authentication) for store
locations, renewal, and the trade-offs against API-key authentication.

## Secrets

Stores named credentials for this DartClaw instance under `<data_dir>/credentials/named/`, one owner-only JSON file per
name. A stored credential resolves as `credentials.<name>` at every config load, so it needs no `credentials:` block in
YAML and survives `dartclaw service install` regenerating the unit or plist file.

The store is derived from `data_dir`, exactly as `auth`'s is: pass the global `--config` for the instance's YAML, and
`--data-dir` whenever `serve` is started with a `--data-dir` that overrides the YAML value.

A name must match `^[a-z0-9][a-z0-9_-]{0,63}$`. The store is addressed by filename, so a name outside that pattern is
refused before any path is built from it.

The store is not a vault: its protection is file permissions. See
[Security § Named Credential Storage](security.md#named-credential-storage).

### `secrets set`

```bash
dartclaw secrets set brave-search --type api-key
printf '%s' "$KEY" | dartclaw secrets set brave-search --type api-key
dartclaw secrets set github-main --type github-token --repository org/app
```

Reads the value from stdin only – a masked prompt on a terminal, showing one `*` per typed character and never the
value, or a piped value with its trailing newline stripped. No option carries the value: a secret on a command line is
recorded in shell history and visible in the process list. Interrupting the prompt with Ctrl-C restores your terminal,
stores nothing, and exits `130`.

| Flag | Meaning |
|---|---|
| `--type api-key\|github-token` | Required. Inferring the type from the value would let a rotated token in a new format silently change an entry's type. |
| `--repository org/name` | Repository policy, valid only with `--type github-token`. |
| `--data-dir <path>` | The instance's data directory, when `serve` overrides the YAML value. |

Writing an existing name overwrites it silently. Exits `0` on success. An invalid `--type` value uses package:args'
usage exit code `64`; a missing `--type`, invalid name, incompatible option, empty value, or unwritable store exits `1`.

### `secrets list`

```bash
dartclaw secrets list
```

Prints one row per credential name with its type and where its value comes from – `store`, `config` (a literal in
YAML), or `env` (a `${VAR}` reference, named). A name held in both the store and `credentials:` is marked as shadowing
the config entry, which the store's entry wins over. No value and no value prefix is ever printed: a prefix is enough to
confirm a guess, and the name already identifies the entry. Exits `0`.

### `secrets rm`

```bash
dartclaw secrets rm brave-search
```

Removes the stored entry only. A `credentials.<name>` block of the same name in YAML is untouched and reported, and it
resolves again at the next config load. Exits `0` on success, `1` on an invalid name or a name that is not stored.

### `secrets audit`

```bash
dartclaw secrets audit
```

Read-only. Makes no network call and no provider call, and prints no value or value prefix. Reports five classes:

| Class | What it finds |
|---|---|
| Literals in config | A `credentials.<name>`, `search.providers.<id>.api_key`, or `github.webhook_secret` holding a literal value rather than a `${VAR}` reference or a stored entry. |
| Unresolvable references | A `${VAR}` that resolves to nothing, named with the variable. |
| Shadowed entries | A name present in both the store and `credentials:`. |
| Orphans | A `credentials.<name>` entry no `credential:` reference consumes. `anthropic` and `openai` are consumed by name, so they are never orphans. |
| Permissions | The config file, a credential directory, or a file under `<data_dir>/credentials/` accessible beyond its owner. Inside the dedicated Codex home (`credentials/codex/`), whose modes the `codex` CLI sets, only `auth.json` is judged by its own mode; any other entry is reported only when no owner-only directory between it and that home keeps other users out. Not applicable on Windows, where POSIX modes are not the access boundary; the class is reported as such and the exit code does not differ by platform for the same logical state. |

Exits `0` when nothing is found, `1` on any finding – so it can gate a deployment.

## Runners

Runner output is derived from active execution leases plus healthy cached workers. IDs identify observed runtime runners,
not preallocated pool slots; workers are created lazily and may disappear after release or failed health checks.

### `runners list`

```bash
dartclaw runners list
dartclaw runners list --json
```

### `runners show`

```bash
dartclaw runners show 0
dartclaw runners show 0 --json
```

## Config

### `config show`

```bash
dartclaw config show
dartclaw config show --json
```

### `config get`

```bash
dartclaw config get agent.model
dartclaw config get alerts.enabled
```

Reads the value from the running server. The server does not report every key, for example `channels.slack.mode`; the
command then says so and points to `dartclaw.yaml`.

### `config set`

```bash
dartclaw config set alerts.enabled false
dartclaw config set tasks.artifact_retention_days 30
dartclaw config set alerts.enabled false --json
```

Prints `Applied` when the running server uses the new value, and `Saved (restart required)` when it takes effect at the
next restart.

### `config schema`

```bash
dartclaw config schema
dartclaw config schema --out dartclaw.schema.json
```

Emits the config JSON Schema for the running binary's version without loading configuration or connecting to a server.
Without `--out`, JSON goes to stdout; `--out` writes the same bytes and overwrites an existing file. The parent directory
must exist. See [Editor support](configuration.md#editor-support) for attaching it to `dartclaw.yaml`.

## Jobs

`jobs list` and `jobs show` read the current YAML configuration. Built-in jobs such as
[Dreaming](scheduling.md#dreaming) appear in **Scheduling** when loaded.

### `jobs list`

```bash
dartclaw jobs list
dartclaw jobs list --json
```

### `jobs create`

```bash
dartclaw jobs create --name daily-summary --schedule "0 8 * * *" --prompt "Summarize yesterday"
dartclaw jobs create --name nightly-review --schedule "0 22 * * *" --type task --title "Review backlog" --description "Inspect stale tasks"
dartclaw jobs create --name daily-summary --schedule "0 8 * * *" --prompt "Summarize yesterday" --json
```

### `jobs show`

```bash
dartclaw jobs show daily-summary
dartclaw jobs show daily-summary --json
```

### `jobs delete`

```bash
dartclaw jobs delete daily-summary --yes
dartclaw jobs delete daily-summary --yes --json
```

Use `--yes` (or `-y`) to proceed without a prompt; otherwise stdin must be a terminal and confirmation is requested on stderr (`y`/`yes` proceeds), while a non-terminal invocation refuses with exit `1` and sends no request.

### `jobs run`

```bash
dartclaw jobs run daily-summary
dartclaw jobs run daily-summary --json
```

Starts a runnable job in the active scheduler. For example, `dartclaw jobs run dreaming` runs the loaded
Dreaming job even while its timer is paused. Observe configured delivery and server logs for
the outcome. A job created or edited through the API, the tool or the Scheduling page is loaded live, so it is runnable
as soon as that write returns.

## Projects

### `projects list`

```bash
dartclaw projects list
dartclaw projects list --json
```

### `projects add`

```bash
dartclaw projects add --name dartclaw --remote-url git@github.com:DartClaw/dartclaw.git --credentials-ref github-main
dartclaw projects add --name docs --remote-url https://github.com/org/docs.git --branch main --credentials-ref github-main
dartclaw projects add --name dartclaw --remote-url git@github.com:DartClaw/dartclaw.git --credentials-ref github-main --json
```

### `projects show`

```bash
dartclaw projects show <project-id>
dartclaw projects show <project-id> --json
```

### `projects fetch`

```bash
dartclaw projects fetch <project-id>
dartclaw projects fetch <project-id> --json
```

### `projects remove`

```bash
dartclaw projects remove <project-id>
dartclaw projects remove <project-id> --yes
dartclaw projects remove <project-id> --yes --json
```

Use `--yes` (or `-y`) to proceed without a prompt; otherwise stdin must be a terminal and confirmation is requested on stderr (`y`/`yes` proceeds), while a non-terminal invocation refuses with exit `1` and sends no request.

## Sessions

### `sessions list`

```bash
dartclaw sessions list
dartclaw sessions list --type task
dartclaw sessions list --type task --json
```

### `sessions show`

```bash
dartclaw sessions show <session-id>
dartclaw sessions show <session-id> --json
```

### `sessions messages`

```bash
dartclaw sessions messages <session-id>
dartclaw sessions messages <session-id> --limit 20 --full
dartclaw sessions messages <session-id> --limit 20 --json
```

`--limit N` shows the newest N messages, oldest first.

### `sessions archive`

```bash
dartclaw sessions archive <session-id>
dartclaw sessions archive <session-id> --json
```

### `sessions delete`

```bash
dartclaw sessions delete <session-id> --yes
dartclaw sessions delete <session-id> --yes --json
```

Use `--yes` (or `-y`) to proceed without a prompt; otherwise stdin must be a terminal and confirmation is requested on stderr (`y`/`yes` proceeds), while a non-terminal invocation refuses with exit `1` and sends no request.

### `sessions cleanup`

```bash
dartclaw sessions cleanup --dry-run
dartclaw sessions cleanup --enforce
```

Preview checks the installation and reads the database without writing. Stop `serve` before enforcing cleanup,
including workflow artifact pruning. Enforcement takes the same writer lock as serving. The server counts
sessions in PostgreSQL. Cleanup ignores old session files and the former disk budget.
The [store report](configuration.md#session-maintenance) shows planned and applied actions, held copies and
incomplete removal. The CLI uses the configured task-artifact age and the separately enabled workflow policy.
Verify workspace copies and backup expiry independently. For external evidence, retain the target and digest
before [withdrawal and explicit purge](slack.md#correct-or-withdraw-slack-evidence).

## Tasks

### `tasks list`

```bash
dartclaw tasks list
dartclaw tasks list --status running --limit 10
dartclaw tasks list --status running --json
```

### `tasks show`

```bash
dartclaw tasks show <task-id>
dartclaw tasks show <task-id> --json
```

### `tasks create`

```bash
dartclaw tasks create --title "Fix alerts" --description "Review 0.16.4 alert routing"
dartclaw tasks create --title "Review PR" --description "Inspect project state" --project <project-id> --provider codex --auto-start
dartclaw tasks create --title "Fix alerts" --description "Review 0.16.4 alert routing" --json
```

### `tasks start`

```bash
dartclaw tasks start <task-id>
dartclaw tasks start <task-id> --json
```

### `tasks cancel`

```bash
dartclaw tasks cancel <task-id>
dartclaw tasks cancel <task-id> --json
```

### `tasks review`

```bash
dartclaw tasks review <task-id> --action accept
dartclaw tasks review <task-id> --action push_back --comment "Tighten the API error handling"
dartclaw tasks review <task-id> --action accept --json
```

## Feedback

### `feedback list`

```bash
dartclaw feedback list
dartclaw feedback list --task <task-id>
dartclaw feedback list --project acme --resolution push_back --since 7d
dartclaw feedback list --run <run-id> --resolver-kind admin --json
```

Lists review feedback rows newest first, as a table (CREATED, RESOLUTION, RESOLVER, SURFACE, TASK, RUN, STEP, PROJECT,
TEXT) or, with `--json`, the server's list. Filters: `--project`, `--task`, `--run` (a run's gate rows and its child
tasks' rows), `--step`, `--resolution` (`accept`, `reject`, `push_back`, `approved`, `rejected`, `changes_requested`),
`--resolver-kind` (`admin`, `channel`, `agent`, `mcp`, `system`, `unknown`), and `--since`/`--until` (inclusive; ISO-8601
or relative `30m`, `2h`, `7d`). `--limit` defaults to the server's 50 and caps at 500. An unknown `--resolution` or
`--resolver-kind` is a usage error (exit 64) that lists the allowed values. No match prints `No feedback found.`, or
`[]` with `--json`. Requires a server on PostgreSQL storage.

## Metrics

### `metrics`

```bash
dartclaw metrics
dartclaw metrics --since 7d
dartclaw metrics --since 2026-11-01T00:00:00Z --until 2026-11-15T00:00:00Z --project acme --kind workflow
dartclaw metrics --since 14d --workflow implement-plan
dartclaw metrics --json
```

Prints human interventions, start → accepted (task) or start → completed (workflow run) time, tokens and estimated USD
for each top-level task, workflow run and scheduled prompt-job fire created in the range, newest first, then a totals
line. A workflow run's child tasks are summed into its row, never listed. The table has the columns KIND, ID, TITLE,
PROJECT, STATUS, CREATED, INTERVENTIONS, TIME, IN_TOKENS, OUT_TOKENS, CACHE_R, CACHE_W and USD; `--json` prints the
server's report from [`GET /api/metrics/runs`](web-ui-and-api.md#run-metrics). Nothing is stored: each figure is
derived from review feedback rows, task status events, turns, run timestamps, prompt-job run records and the
providers' session cost estimates when the command runs.

- `--since`/`--until`: inclusive, ISO-8601 or relative `30m`, `2h`, `7d`; the default range is the last 30 days to now.
- `--project`: tasks bound to the project and workflow runs whose `PROJECT` is it; prompt-job fires have no project, so
  none are listed.
- `--kind`: `task`, `workflow` or `prompt_job`. Any other value is a usage error (exit 64) that lists the allowed values.
- `--workflow <name>`: only workflow runs of that definition, with totals over them alone, matched on the definition
  name recorded on each run, so runs of a since-deleted definition still count. It implies `--kind workflow`; beside
  any other `--kind` the server refuses it and the command prints the refusal and exits 5. Use it to compare one
  workflow over two ranges, such as the two weeks before and after a change.

A metric whose input is missing reads `n/a` for that row alone and is left out of that metric's total; the totals line
says how many rows each total excluded, and gives the time total as a sum with the mean over the rows it counted.
Prompt-job fires show tokens only. USD reads `partial` when some of a row's turns reported no estimate and
`not reported` when none did or when a scheduled fire's session holds more than that fire's one turn, never `$0`.
`dartclaw metrics --help` prints the definition of each metric; the [tasks guide](tasks.md#run-outcome-metrics)
explains them. A total that counted no row reads `n/a`, and USD reads `n/a` when no row had tokens. No match prints
`No runs found.` and a totals line reading `n/a`, exiting 0, or an empty `rows` list with `--json`. Requires a server on
PostgreSQL storage.

## Search and Index

### `search download-model`

```bash
dartclaw search download-model
dartclaw search download-model --json
```

Downloads and verifies the one supported local embedding model,
`embeddinggemma-300M-Q8_0.gguf`, under `<data_dir>/models`. Exact existing bytes are reused. New bytes are streamed to a
temporary file and published only after their size and checksum match; an interrupted or invalid download is not
published. DartClaw does not download the model during startup. The result includes the model's licence and reports
whether verified bytes were reused or downloaded.

If acquisition fails, check network access and disk space, then run the same command again. A missing or corrupt model
does not make DartClaw switch providers automatically.

### `search inspect`

```bash
dartclaw search inspect --corpus memory --query "release policy"
dartclaw search inspect --corpus conversation --query "release policy" --limit 10
dartclaw search inspect --corpus memory --query "release policy" --json
```

Queries the authenticated running server for hybrid ranking evidence. `--corpus` is required and accepts `memory` or
`conversation`; `--query` must be nonblank; `--limit` defaults to 20 and accepts 1–20. Human output shows each result's
locator or session/message identity, role, score and bounded snippet, then each considered candidate's lexical rank,
vector rank, two contributions, fused score and source layer. It ends with the selected corpus's unembedded count and
any degradation. `--json` preserves the API response described in
[Web UI & API Reference](web-ui-and-api.md#inspect-search-ranking).

Inspection returns the connected-command server or authentication exit code when the server cannot be reached or
access is refused. A `503` response means hybrid inspection is unavailable; use memory status and the rebuild recovery
below rather than treating an empty inspection as healthy.

### `token show`

```bash
dartclaw token show
```

### `token rotate`

```bash
dartclaw token rotate
```

### `rebuild-index`

```bash
dartclaw rebuild-index
dartclaw rebuild-index --json
```

Stop the server before rebuilding. Both `dartclaw rebuild-index` and `dartclaw-workflow rebuild-index` take
the server writer lock and verify the installation. Workflow execution and status in standalone mode use
the separate file checkpoint.

The rebuild reads canonical memory in each eligible workspace and reopens eligible conversation originals
and evidence in PostgreSQL. Lexical repair works with plain PostgreSQL. With `search.backend: hybrid`,
the command also reconciles vectors from the same authorized sources. If embeddings fail, check the reported
coverage, repair the provider and repeat the command. See [Search](search.md#postgresql-language-aware-search).
With `--json`, a rebuild that cannot complete prints `{"error": "<message>"}` and exits `1`.

## Traces

### `traces list`

```bash
dartclaw traces list
dartclaw traces list --provider claude --since 1h --limit 20
dartclaw traces list --provider claude --since 1h --limit 20 --json
```

The human table reports the exact tool-call count. Truncated detail is shown as `<total> (<retained> retained)`.

### `traces show`

```bash
dartclaw traces show <turn-id>
dartclaw traces show <turn-id> --json
```

## Workflows

### `workflow list`

```bash
dartclaw workflow list
dartclaw workflow list --json
```

The human table includes a `VARIABLES` column naming each workflow's required variables (name only), so you can compose a `run` command without inspecting `--json`. The `--json` output is unchanged and carries the full variable objects (required flag, description, default) under `variables`.

The `SOURCE` column, and `source` under `--json`, reads `builtIn` for a definition shipped with DartClaw and `instance` for one from the data directory. A definition from a project's own `workflows/` directory is listed as its own row: the `SOURCE` column reads `project:<id>`, and the `--json` entry has `source: "project"` with the id in `project`. See [Where definitions come from](workflows.md#where-definitions-come-from).

### `workflow show`

Print the definition `workflow run` starts with the same project and variables, either as authored or fully resolved.

```bash
dartclaw workflow show <name>
dartclaw workflow show <name> --resolved            # apply stepDefaults and variables, fill in each agent step's provider, model and effort
dartclaw workflow show <name> --resolved --step <id>  # emit a single resolved step
dartclaw workflow show <name> --json                # the YAML and where the definition comes from
dartclaw workflow show <name> --standalone          # load from the local registry, bypass the server; without a project, no project's own definition
dartclaw workflow show <name> --project <id>        # the definition that project's runs use
dartclaw workflow show <name> --resolved --var KEY=VALUE  # repeatable; PROJECT selects the project as in run
```

| `--json` field | Meaning |
|---|---|
| `yaml` | The authored or resolved YAML |
| `definition` | `name`, `source` (`project`, `instance` or `builtIn`), `project` for a project's own, and `path` (`null` for a built-in read from the binary) |
| `stepValues` | `"configured"`, with `--resolved` only: the values below are configuration, not what a harness reported |
| `steps` | With `--resolved` only: each agent step's `id` and `name`, and its `provider`, `model` and `effort` as `{value, source}` with optional `role` and `fromStep` |

[Inspecting Resolved Workflows](workflows.md#inspecting-resolved-workflows) explains each `source` and when a server's
values lag the config file. A project's own definition that fails to load makes `show` and `run` fail with its path and
errors, and so does a project that does not exist.

### `workflow run`

```bash
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout                 # a plan directory
dartclaw workflow run implement-plan --var FEATURE=dev/specs/checkout/s02-payment.md  # one story's spec
dartclaw workflow run implement-plan --standalone --force --var FEATURE=dev/specs/checkout
dartclaw workflow run implement-plan --standalone --json --var FEATURE=dev/specs/checkout
dartclaw workflow run implement-plan --approvals=auto-on-stall --var FEATURE=dev/specs/checkout
```

`andthen:plan` writes the plan directory `implement-plan` takes. See
[`implement-plan`](workflows.md#implement-plan--run-a-plan-or-one-story).

`--approvals` overrides `workflow.approvals` for one run. Values: `manual` (pause on `needsInput` and `approval`), `auto-on-stall` (auto-resolve `needsInput`, still pause at explicit approvals), `auto` (auto-resolve both).

A start that is refused, for example for a missing variable, a malformed `BRANCH` or a dirty checkout, creates no run
and prints the reason to standard error. Standalone it exits 1, connected 5.

`--no-skill-bootstrap` was removed in 0.32 and is now a usage error. No run copies skills any more, so drop it from your
scripts.

### `workflow runs`

```bash
dartclaw workflow runs
dartclaw workflow runs --standalone
dartclaw workflow runs --status running --definition implement-plan --json
dartclaw-workflow runs
```

`--standalone` lists the runs in `<data_dir>/standalone/execution.json`, newest first, without a server. It reads that
store directly and takes no execution lease, so it answers while another process executes a run. The lean
`dartclaw-workflow runs` lists the same store; `--standalone` is accepted there and always on. The connected and
standalone listings read separate stores, so neither shows the other's runs.

Both lanes take `--status`, `--definition` and `--json`, and print the same table (ID, DEFINITION, STATUS, STARTED). The
standalone listing refuses an unknown `--status` with exit 64, naming the accepted values: `pending`, `running`,
`paused`, `awaitingApproval`, `completed`, `failed`, `cancelled`. The connected listing sends the value to the server.

Standalone `--json` prints an array of full run records, each with `id`, `definitionName`, `status`, `startedAt`,
`updatedAt` and `variablesJson`. `variablesJson` holds the plan or story the run was started on, under the variable its
definition declares (for example `FEATURE` or `TARGET`). `origin.surface` gives where the run was started (for example
`cli`), and `project` is the run's `PROJECT` value, or `null` when it names none. The connected `--json` prints the
server's list unchanged, without `project`.

With no store yet, the standalone listing prints `No workflow runs found.` (or `[]` with `--json`), exits 0 and creates
nothing. An unreadable store prints its format error and exits 1.

### `workflow pause`

```bash
dartclaw workflow pause <run-id>
dartclaw workflow pause <run-id> --json
dartclaw workflow pause <run-id> --standalone
```

Connected pause holds the checkpoint, cancels this run's queued and running agent tasks, and waits for every
interrupted agent execution to stop. After the command succeeds, you can inspect or edit the inline checkout or the run's shared worktree.
Partial edits stay in place. If DartClaw cannot confirm a stop, pause fails with the affected task IDs and the run stays
paused. A cancelled task row alone gives you no confirmation that the checkout is safe.

With `--standalone`, pause changes the saved run status and interrupts its owner. Wait for the standalone owner process
to exit before editing its checkout.

### `workflow resume`

```bash
dartclaw workflow resume <run-id>
dartclaw workflow resume <run-id> --json
dartclaw workflow resume <run-id> --candidate <candidate-id>
dartclaw workflow resume <run-id> --standalone
```

Resume creates fresh tasks for interrupted work, preserving completed steps, settled items and checkout edits.
While a connected pause is in progress, resume refuses immediately. Send a new resume request after pause succeeds.
After an unconfirmed-stop failure, a new resume request can proceed once the same server confirms container teardown.
Restarting the server leaves an unconfirmed hold blocked.
Connected pause also refuses a checkout handoff for a recovered run with task history from before this server started.
If teardown quarantined the provider's last worker slot, resume clears the confirmed hold and work waits for a
server restart to restore capacity.

For a connected execution-surface hold, use `dartclaw workflow status <run-id>` and review the reported Git changes.
Pass that candidate ID to `resume --candidate`. If the candidate changes, inspect the new hold before approving.

### `workflow retry`

```bash
dartclaw workflow retry <run-id>
dartclaw workflow retry <run-id> --standalone
```

Retry resumes a failed run from its checkpoint. If a top-level loop exhausted its iteration limit and failed,
correct the failure and start a new workflow run.

### `workflow cancel`

```bash
dartclaw workflow cancel <run-id>
dartclaw workflow cancel <run-id> --feedback "Reject current review"
dartclaw workflow cancel <run-id> --feedback "Reject current review" --json
dartclaw workflow cancel <run-id> --standalone --feedback "Reject current review"
```

`resume`, `cancel`, `pause`, and `retry` accept `--standalone` (with `--force`), using `<data_dir>/standalone/execution.json`. No database or `dartclaw serve` process is required. The engine's state-transition guards still apply: retrying a non-`failed` run, or resuming a finished one, prints a reason and exits non-zero. Like `workflow run --standalone`, these abort if a server is reachable on the resolved loopback port unless `--force` is added.

Standalone commands execute only the requested run; starting another command does not recover other runs. After an abruptly killed process leaves a `running` run, `resume <run-id> --standalone` continues it at the interrupted step. While another process still owns the data directory, `run`, `resume` and `retry` exit `1` with one line naming that process and its run.

The first command to take ownership after a killed process (`run`, `resume` or `retry`) also ends the agent processes that process left running, before it starts any of its own. On Windows, stop them yourself.

### `workflow status`

```bash
dartclaw workflow status <run-id>
dartclaw workflow status <run-id> --json
dartclaw workflow status <run-id> --standalone
dartclaw workflow status <run-id> --standalone --json
```

The table names the branch that holds the run's work (`Branch:`) and why the work stayed local (`Kept local:`) once the
run recorded them; see [Publish choice and local ending](workflows.md#publish-choice-and-local-ending).

Connected `--json` gives each entry in `steps` the `provider`, `model` and `effort` recorded on its task; see
[Workflow API](web-ui-and-api.md#workflow-api).

`--standalone --json` adds an `owner` object that says which process owns standalone execution in the data directory. It answers without waiting for that process.

| Field | Meaning |
|---|---|
| `owner.active` | `true` while a process holds the data directory, `false` otherwise |
| `owner.pid` | The owning process. Present only while active |
| `owner.runId` | The run it executes, which can differ from the run you asked about. Present only while active, and `null` until a new run exists |

`pid` and `runId` are both `null` in the rare case that the owner is active but cannot be identified.

- A `running` run whose `owner` is inactive, or is executing another run, was orphaned. Continue it with `resume --standalone` once no owner is active.
- After `pause` or `cancel` from another process, `status` changes at once. The owner has finished writing when `owner.active` is `false`.

### `workflow validate`

```bash
dartclaw workflow validate path/to/workflow.yaml
dartclaw workflow validate path/to/workflow.yaml --skills   # also probe each step's provider for its skill ref
```

The verdict is the one a start reaches. The config's role defaults and default provider can change it, so `validate` reads the same config as `workflow run --standalone`: `--config`, then `DARTCLAW_CONFIG`, then `DARTCLAW_HOME`, then `.dartclaw/dartclaw.yaml` in the current directory, then `~/.dartclaw/dartclaw.yaml`. Run it from the checkout the workflow runs in.

`--skills` is opt-in and additive: after the structural validation it probes each agent step's referenced skill against that step's resolved provider and emits a **warning** (naming the step id, skill ref, and provider) for any ref the provider cannot resolve — catching a whole class of green-but-broken YAMLs before any tokens are spent. It never changes exit codes: unresolvable refs stay warnings, and if the provider CLI is missing or the probe otherwise fails the command still returns the structural verdict plus a note that skill resolution could not be checked. Default `validate` (without `--skills`) is unchanged and runs no probe.

For a `dartclaw:<skill>` ref, `--skills` runs the same [plugin check](andthen-skills.md#the-plugin-check) a run does: the `dartclaw` plugin must be installed, enabled and at DartClaw's version in the step's provider. A failed check is a warning per step with the reason and the commands to run, and the exit code stays the structural verdict's:

```text
[step=discover-plan-state] skill "dartclaw:discover-andthen-plan" is not resolvable for provider "claude": Plugin dartclaw@dartclaw is not installed for provider "claude"; 0.32.1 is required. Run `…`.
```

When the plugin has no skill of that name, the warning lists the skills it has. A failed plugin check is reported instead, but a plugin state that cannot be read does not hold the warning back:

```text
[step=discover-plan-state] skill "dartclaw:discover-plan" is not resolvable for provider "claude": Plugin dartclaw@dartclaw 0.32.1 has no such skill. It has: discover-andthen-plan, merge-resolve, propose-improvements, workflow.
```

### `workflow schema`

```bash
dartclaw workflow schema
dartclaw workflow schema > workflow.schema.json
dartclaw-workflow schema
```

Prints the workflow JSON Schema for the running binary's version to stdout, without loading configuration or connecting
to a server. It takes no options. See [Schema-Aware Editing](workflows.md#schema-aware-editing) for using it in an editor.

### `workflow cleanup-skills`

Remove the `dartclaw-*` skills that DartClaw 0.31 and earlier wrote. Later versions write none, because DartClaw's skills
come from the [`dartclaw` plugin](andthen-skills.md#the-dartclaw-plugin), so one run after the upgrade is enough.

```bash
dartclaw workflow cleanup-skills
dartclaw workflow cleanup-skills --include-cwd      # also clean the current working directory
dartclaw workflow cleanup-skills --workspace <path> # also clean this checkout or worktree; may be repeated
```

| Location | What is removed |
|---|---|
| Data directory | Every `dartclaw-*` directory in `.claude/skills/` and `.agents/skills/`, and the `.dartclaw-native-skills` marker |
| Configured projects (the current directory if none is configured) and named agents' workspaces, plus any explicit `--workspace` paths | In `.claude/skills/` and `.agents/skills/`, `dartclaw-*` links and `dartclaw-*` copies that hold a `.dartclaw-managed` marker. The same for the agent definitions the oldest releases wrote, `.claude/agents/dartclaw-*.md` and `.codex/agents/dartclaw-*.toml`. |
| Configured project repositories and the current directory's own repository when selected | Matching lines in Git's `info/exclude`. A named agent's workspace, a linked worktree or an extra `--workspace` path cannot redirect this edit. |

Everything else stays, including your own skills. The command prints which locations it cleaned, which had nothing to
remove and which it skipped because they are missing.

## Deployment and Services

The `deploy` family has been **removed**. `dartclaw init` carries its prerequisite checks and
[`dartclaw service`](#service) is the only install path — for both the user-scoped service and the boot-started
system daemon `deploy` used to generate.

### `init`

```bash
dartclaw init                  # interactive setup wizard
dartclaw init --non-interactive
dartclaw init --workflow       # minimal standalone config for running workflows
dartclaw init --personalize    # re-seed conversational onboarding (existing installs)
dartclaw init --apply-drafts   # apply USER.md.draft / SOUL.md.draft from onboarding
dartclaw setup                 # alias for `dartclaw init`
```

Key flags:

| Flag | Effect |
|------|--------|
| `--workflow` | Write a minimal standalone workflow config under `./.dartclaw`; skips HTTP/channel/container setup. Prints the bare `workflow run --standalone` command when using the default cwd-local config. See [Workflows § Standalone CLI](workflows.md#standalone-cli-zero-server). |
| `--personalize` | Re-seed first-run personalization without rerunning full setup. Reruns write `USER.md.draft` and `SOUL.md.draft` so curated behavior files are not overwritten; review them in web chat. |
| `--apply-drafts` | Apply reviewed `USER.md.draft` / `SOUL.md.draft` from onboarding. Prompts before replacing `SOUL.md` in an interactive terminal. |
| `--non-interactive` (`-n`) | Run without prompts; required inputs must come from flags or existing config. |
| `--content-guard-model <model>` | Save the classifier model for an enabled Codex content guard. Non-interactive setup requires this flag or an existing `guards.content.model` for that guard. |
| `--no-content-guard` | Disable the content guard during server or standalone workflow setup. |
| `--[no-]provision-database` | Create the restricted `dartclaw` PostgreSQL role, database and schema through a one-time administrator connection, store the runtime URL as the named credential `dartclaw-postgres`, and bootstrap the schema. Default: only when no database reference is configured and `DARTCLAW_DATABASE_URL` is unset. The administrator connection is `DARTCLAW_DATABASE_ADMIN_URL` or the local Unix socket as the OS user (`PGHOST`/`PGPORT`/`PGUSER` honoured); it is never stored. See [PostgreSQL § Provision the Database](postgresql.md#provision-the-database). |
| `--reset-database-password` | Fresh setup refuses to repurpose an existing role. Rotate an installed role’s password through PostgreSQL and update the named credential. |

The personalization flow is described in [Getting Started](getting-started.md) and [Customization](customization.md); the workspace files it scaffolds are documented in [Workspace](workspace.md).

### `service`

```bash
dartclaw service status
dartclaw service install
dartclaw service start
dartclaw service stop
dartclaw service uninstall

# Boot-started system daemon (requires root and an explicit instance)
sudo dartclaw service install --system --instance-dir /opt/dartclaw --service-user alice
sudo dartclaw service start --system --instance-dir /opt/dartclaw
```

`service` is the only install path, in one of two scopes. It is unsupported on native Windows in both; run
`dartclaw serve` directly or use operator-managed process supervision.

| Option | Applies to | Description |
|--------|-----------|-------------|
| `--system` | all subcommands | Act on the system-scoped, boot-started service instead of the user-scoped one. Requires root: `install`, `uninstall`, `start` and `stop` refuse without it, naming the missing privilege, and write nothing; `status` reports `unknown` with the same `sudo` hint. Also requires an explicit `--instance-dir` or `--config`, because `sudo` replaces `HOME` with root's. |
| `--service-user <name>` | `install` | OS user a `--system` service runs as. Defaults to `SUDO_USER`; install refuses rather than running the daemon as root when neither resolves. |
| `--instance-dir <path>` | all subcommands | Instance directory selecting the unit; units are instance-scoped in both scopes. |
| `--config <path>` | all subcommands | Config selecting the instance. Defaults to the global `-c/--config`. |
| `--bin-path <path>` | `install` | Path to the `dartclaw` binary (default: searches `PATH`). |
| `--source-dir <path>` | `install` | Source tree root carried into the unit for clone-based deployments. |

| Scope | macOS | Linux |
|-------|-------|-------|
| user (default) | LaunchAgent in `~/Library/LaunchAgents`, `gui/<uid>` domain | `systemd --user` unit in `~/.config/systemd/user`, `WantedBy=default.target` |
| `--system` | LaunchDaemon in `/Library/LaunchDaemons`, `system` domain, `RunAtLoad`, `UserName` | unit in `/etc/systemd/system`, `WantedBy=multi-user.target`, `User=`, `Restart=always`, filesystem hardening |

The two scopes are independent: acting on one leaves the other's unit for the same instance directory untouched.
No secret is written into a generated unit file in either scope — credentials come from config and the `dartclaw auth`
stores. See [Deployment](deployment.md#system-scoped-service-boot-started) for the full system-scope walkthrough.

On macOS, `service install` records the absolute entries from the current `PATH` in the generated definition so
configured provider and channel executables remain resolvable under launchd. Run `service install` again to refresh the
loaded definition after changing that PATH.

### `google-auth`

```bash
dartclaw google-auth
```
