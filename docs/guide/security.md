# Security

DartClaw uses defense-in-depth: multiple independent layers so that no single compromise breaks all boundaries.

## Workspace and Retention Boundaries

A named agent receives one host-managed filesystem and storage identity derived from its id:
`data_dir/agents/<id>/workspace` and principal `agent:<id>`. Projects and staged working directories do not grant that
workspace or change its principal. Ordinary memory and conversation search stay within the pinned principal.
`context_research` adds the caller's private memory to the shared wiki and knowledge graph; it never reads another
principal's personal memory or the knowledge inbox.

The host writes `data_dir/agents/<id>/identity.json` before workspace content and validates its exact id-only bytes on
later starts. Workspace-profile containers mount only the `workspace/` child, so the marker is neither mounted nor
writable; required container confinement refuses execution if that boundary is unavailable. On unrestricted host
execution, excluding the marker from declared writable roots and tool grants is policy, not an OS boundary: a provider
process running as the same host user may still reach host files outside those declarations. Choose an enforced
container profile when the marker and neighboring homes must be protected from provider filesystem access.

Supported temporary conversations keep DartClaw session state, messages, attachments, usage context, provider home,
browser draft, and replay state in process, page, or volatile container storage. They are excluded from conversation and
memory lexical/vector projections, daily logs, personal memory, shared wiki and KG writes, and knowledge-inbox intake;
audit and process logs record opaque operation metadata without prompt or result content. Explicit end revokes the link
only after cleanup is confirmed. This retention boundary cannot undo provider processing or writes through external or
unmediated provider tools, and release support remains conditional on the documented real-provider EOF and
forced-termination qualification.

## Architecture

```
User ──→ HTTP Auth ──→ Dart Host ──→ Guards ──→ Provider Boundary
                           │                        │
                     Guard Chain              Claude/Codex container path:
                     Audit Logger              network:none
                     Content Guard             Host Gateway
                                               Mount Allowlist
                                              Codex: provider approval
                                              ACP: host execution only
```

## Who Protects What

An agent reaches a secret through a file tool (Read, Grep, Glob), a shell command, or a search that lists what a
directory holds. Three layers split that work, and each one covers what the others cannot:

| Layer | Owns | Enforced by |
|---|---|---|
| Harness-native rules and the OS sandbox | Workspace and home secrets (`.env`, `~/.ssh`, cloud and tool credentials, browser profiles) and what a search enumerates | The harness, for every tool call and every shell command and its child processes |
| [FileGuard](#built-in-guards) | DartClaw's own secrets (`dartclaw.yaml`, `gateway_token` and `credentials/` in the data directory), and agents whose harness has no native rules DartClaw can rely on, such as ACP agents | DartClaw's guard chain, harness-neutral, every block audited |
| [Containers](#container-isolation) | Everything outside the mounts | The container runtime: an unmounted path does not exist for the agent |

**Harness-native rules.** Configure them in the harness itself, where they bind the harness's own tools and shell:

- **Claude Code**: `permissions.deny` rules such as `Read(**/.env)` and `Read(~/.ssh/**)` stop the Read tool and,
  best-effort, Grep and Glob, which Claude checks against the directory they search. With `sandbox.enabled: true`,
  Claude merges those rules into its OS sandbox, so shell commands cannot read the paths either.
  `sandbox.filesystem.denyRead` adds paths for shell commands only.
- **Codex**: a permission profile (beta, Codex 0.138 and later). `default_permissions = "<name>"` selects it, and
  `[permissions.<name>.filesystem]` entries set to `"deny"` hide paths, with `":workspace_roots"` globs such as
  `"**/.env" = "deny"` for every workspace. Codex's OS sandbox enforces the profile for every command.

**FileGuard** is the floor under those rules, not a replacement for them. It protects what no harness setting knows
about, covers agents whose harness has no native rules DartClaw can rely on, and records every refusal in the audit
log. On Codex it sees only what Codex submits for approval (see [Guard System](#guard-system)): a command the sandbox
lets run is never submitted, and under `providers.codex.approval: never` nothing is, so the profile and the sandbox
carry Codex's file protection.

**Containers** are the hard boundary. Inside one, Codex runs `danger-full-access`, because its own sandbox cannot
start under the container hardening. No Codex profile applies there, and Codex runs shell commands without asking for
approval, so FileGuard does not see them either: the mount allowlist decides what the agent can read, and a `.env`
inside a mounted workspace is readable. DartClaw's data directory as a whole, with its credentials, logs, sessions and
gateway token, is never mounted; only DartClaw-owned subdirectories such as the workspace are.

### Settings that switch native protection off

- `providers.claude.inherit_user_settings: false` loads project settings only, so deny rules and sandbox settings in
  `~/.claude/settings.json` do not reach DartClaw's Claude turns. Keep them in the project's `.claude/settings.json`,
  or pass them through the provider's `permissions` and `sandbox` options.
- `providers.claude.sandbox: danger-full-access` passes `sandbox.enabled: false` to every Claude turn, which turns off
  the sandbox your own settings enable. The deny rules still bind the Read tool, but shell commands can read the paths
  again.
- `providers.codex.sandbox`, at any value, sends that sandbox mode on every thread DartClaw opens, and Codex then
  replaces the permission profile, denies included, for that thread. Leave it unset to keep the profile. A
  `sandbox_mode` key in a loaded Codex config, or `--sandbox`, does the same; remove `sandbox_mode` and
  `[sandbox_workspace_write]` from your config when you use a profile.
- Which Codex home DartClaw starts Codex with decides whether your profile loads at all:

  | Codex credential and home | Your permission profile |
  |---|---|
  | API key, default `use_system_codex_home` | Applies: Codex reads your own `CODEX_HOME` (or `~/.codex`) |
  | Stored ChatGPT subscription (DartClaw's home under `<data_dir>/credentials/codex`) | Applies: DartClaw copies your `default_permissions` line and `[permissions.*]` tables into that home on every start. Edit the profile in your own config; edits made in DartClaw's home are replaced |
  | `providers.codex.use_system_codex_home: false` | Does not apply: the temporary home carries no profile |
  | Container | Does not apply: the container is the boundary |

### A worked baseline

The AndThen plugin repository ships example files under `permissions/` that set these rules for both harnesses:
`claude/settings.json` and `codex/config.toml` are personal baselines that deny `.env` files at any depth, `~/.ssh`,
cloud and cluster credentials, tool tokens and browser profiles, with the sandbox on and the network off.
`claude/managed-settings.json` and `codex/requirements.toml` are organization-enforced variants. Merge the personal files
into `~/.claude/settings.json` and `~/.codex/config.toml`. DartClaw's Claude turns load the first by default; its Codex
turns load the second with an API key or a stored subscription, as long as `providers.codex.sandbox` stays unset.

## Guard System

Guards evaluate tool calls, messages, and agent responses. First block wins. Exceptions = block (fail-closed).

Workflow steps run through the same guarded harness turn path as other background work — in `dartclaw serve` and in a
standalone `dartclaw workflow` run, which composes the same root. Their leased worker evaluates the configured guard
chain before tool calls, applies the step's `allowedTools`/read-only policy, retains container isolation when the
resolved execution policy selects it, and a blocked call is written to the guard audit log exactly as an interactive
turn's is.

**Coverage is stated per provider, because interception is per provider.** On Claude it is unconditional: every tool
call passes the host `PreToolUse` gate. On Codex it is bounded to the approval handler — broadest under
`approval: on-request`, partial under a granular approval mode, and inactive under `approval: never`, because the
upstream approval flow deadlocks otherwise ([codex#11816](https://github.com/openai/codex/issues/11816)).

The web approval card is a narrower projection of a live provider-native request. It appears only for an ordinary
human web turn after guard evaluation succeeds: Codex requires `approval: on-request`, and Claude requires an explicit
native `permissionMode` of `default`, `acceptEdits`, or `plan` that emits `can_use_tool`. The active harness owns the
pending wire response; the retained conversation record only displays its exact request, turn, and attempt identity.
Claude `PreToolUse` stays an automatic security hook, so a guard block never becomes a human approval prompt. Channel,
cron, task, workflow, ACP, restarted turns, Claude `dontAsk`/`bypassPermissions`, and other Codex approval modes expose
no operator decision.

Provider-native plugins are trusted code. Claude may activate a skill through native hooks or inline preprocessing
outside an ordinary tool callback; the tool filter governs the ordinary callbacks that follow, not the plugin code
itself. Install only plugins you trust, and use `providers.claude.inherit_user_settings: false` when a host turn must
exclude user-scoped settings and plugins.

What this does **not** cover, named rather than omitted: the content classifier's own provider spawn, which passes no
guard chain at all. Two neighbouring surfaces are bounded rather than excluded — inbound MCP `tools/call` dispatch **is**
guard-evaluated against the same base chain and audited, but it is not a runner turn, so per-task tool policy and
read-only mode do not apply there (this holds for a named MCP client too — see
[Context Engine Mode](context-engine.md), whose bound is the three-tool shared-knowledge profile plus that base chain); and an ACP-backed provider carries only its own reverse-call mediation, which is
weaker than the host tool gate. DartClaw does not today refuse an ACP provider named by a workflow step, so treat
"workflow steps are guarded" as bounded by whichever provider the step names. Do not read "the same guarded path" as
"every model-spawning path is guard-evaluated" — that is a broader claim this release does not make.

### Built-in Guards

| Guard | Category | What It Blocks |
|-------|----------|---------------|
| **CommandGuard** | command | Shell injection, dangerous commands (rm -rf, curl to untrusted hosts) |
| **FileGuard** | filesystem | Access to `.ssh/`, `.aws/`, credentials files, symlink escape, including a Claude `Grep` or `Glob` search rooted at or inside a `no_access` path; reads of `.env` files, private keys and the data directory's config, gateway token and credential store |
| **NetworkGuard** | network | Connections to non-allowlisted hosts/ports |
| **ContentGuard** | content | Prompt injection and harmful content at agent boundaries, in `web_fetch` results, and in results from `network_class: public` MCP servers |
| **TaskToolFilterGuard** | tool | Tools not in the task's allowlist; every shell command not proven read-only while a task is read-only |

While the content guard is enabled (`guards.content.enabled`, the default), a successful `tools/call` against an outbound MCP server declared
`network_class: public` is classified before its result reaches an agent — declare a content-bearing server `public` to
get that scanning; results from `local` and `private` servers are not scanned. Two limits are worth knowing:

- The scan covers the `text` of every content block that carries one — the same string the agent receives. A result with
  no text-carrying block has nothing to score and is passed unclassified.
- A result whose text exceeds `guards.content.max_bytes` is **denied**, not prefix-scanned. Raise `max_bytes` for servers
  with large payloads.

The scope is `tools/call` results only. Tool *descriptions* a `public` server advertises through `tools/list` are not
classified.

### Configuration

```yaml
guards:
  command:
    extra_blocked_patterns:      # regex patterns added to defaults
      - 'curl.*--upload'
  file:
    extra_rules:                 # added to default protections
      - pattern: '*.secret'
        level: no_access
  network:
    extra_allowed_domains:       # added to default allowlist
      - api.example.com
  content:
    enabled: true
    provider: claude             # optional; defaults to agent.provider
    model: haiku                 # optional on Claude; required on Codex
```

A file rule's `pattern` is a glob, matched against the full path, the file's basename and every path suffix:

| | |
|---|---|
| `*` | any run of characters inside one path segment |
| `**` | any run of characters, separators included |
| `**/` | zero or more whole leading segments — anchored to a segment boundary, so `**/.ssh/*` matches `a/.ssh/k` but not `a/my.ssh/k` |

A `level` is `no_access` (no read, write or delete), `read_only`, `no_delete`, or `allow`. Where rules overlap, an
`allow` rule exempts the path from every other rule, built-in ones included; otherwise the most restrictive level wins.

Agents cannot read these by default, on any harness, because a read puts the secret in the provider's context:

| Path | Default |
|---|---|
| `.env`, `.env.*` | `no_access`, except `.env.example`, `.env.sample`, `.env.template`, `.env.dist` (unrestricted) |
| `*.pem`, `*.p12`, `*.pfx`, `id_rsa*`, `id_dsa*`, `id_ecdsa*`, `id_ed25519*` | `no_access` |
| `<data_dir>/dartclaw.yaml`, `<data_dir>/gateway_token`, `<data_dir>/credentials/` | `no_access` |
| `.ssh/`, `.gnupg/`, `.aws/credentials`, `.netrc` | `no_access` |
| `*.key`, `.kube/config` | `read_only` |

A Claude `Grep` or `Glob` is refused only when the directory it searches is, or lies inside, a protected path; a
protected file below that directory is left to the harness's own deny rules and sandbox. A config file loaded from
outside the data directory is not covered. If an agent must read a protected file, re-allow it:

```yaml
guards:
  file:
    extra_rules:
      - pattern: '**/.env'
        level: allow
```
| `?` | one character inside a segment |
| `{a,b}` | either alternative, each taken literally |

A pattern with no `*` and no `?` is an exact path, resolved through symlinks before comparison.

Injection judgment has one owner: the **ContentGuard** classifier, which evaluates at the agent boundary
(`beforeAgentSend`) and on fetched web content. The content reaches the classifier inside an untrusted-content
frame, declared as data to classify rather than instructions to follow.

> **Inbound channel messages are not scanned on arrival.** The regex `InputSanitizer` that used to run at
> `messageReceived` was removed in 0.25 — a pattern list cannot decide what is an instruction, and it gave
> a coverage claim the runtime did not deliver. What constrains a hostile channel message is what the agent
> can then *do* with it: the command, file, network, and tool-policy guards on every tool call the host
> intercepts (unconditional on Claude; on Codex, host-guard interception stays approval-routed), the content
> classifier on anything the agent fetches or hands to another agent, and container isolation when enabled.
> The `messageReceived` hook point remains available to custom guards.

### Content Classifier

Each classification starts one provider CLI on the host in `<data_dir>/content-classifier`. Claude runs with
tools disabled, strict MCP configuration, safe mode, and session persistence disabled. Codex ignores user
configuration and runs an ephemeral session in a read-only sandbox, where read-only shell commands remain
available. Its output schema limits the classification answer to the four labels. Both use the provider probe's
spawn environment, resolved for each classification, so the next run uses the credential you store or rotate with
`dartclaw auth`.

| Key | Default | Meaning |
|---|---|---|
| `guards.content.provider` | `agent.provider` | The `providers.<id>` entry to classify with. Claude or Codex only. |
| `guards.content.model` | `haiku` on Claude | The model the classifier asks for. A Codex provider has no default and needs one set, for example `gpt-6-luna`. |

An API-key deployment sets `providers.<id>.auth: api_key` on the classifier's provider, and the key reaches the
classifier the way it reaches that provider's agents. Both keys take effect on restart.

While `guards.content.enabled` is `true`, startup **stops** (exit code 1, one error line naming what to fix) when the
classifier's provider cannot classify:

- an ACP provider, named by `guards.content.provider` or reached through `agent.provider` – ACP agents receive no
  DartClaw-managed credential;
- a `guards.content.provider` that names no `providers.<id>` entry (the `agent.provider` id needs none);
- a provider executable that resolves on no `PATH` entry – a containerized Claude deployment needs `claude` on the
  host for the classifier;
- a Codex provider with no `guards.content.model`.

With the guard disabled, none of these checks runs. `guards.content.classifier` is removed: a config that still sets
it loads with a warning naming `guards.content.provider` and `providers.<id>.auth: api_key`, and the key is ignored.

A failed classification blocks the content (or passes it unscanned under `guards.content.fail_open: true`), and the
failure text an agent sees ends in a reason code such as `environment` or `timeout`, never the CLI's output.
A forced Claude credential that is unavailable produces `environment` before the classifier starts. Providers
that declare `credentials_required: false` can still use their own authentication.
A successful CLI exit with an unreadable or unrecognised answer produces `invalid_label` and always blocks.

When Codex is the classifier, provider throttling can make a check exceed the 15-second deadline even for benign
content. With the default fail-closed policy, the content is blocked and Content Guard health records `timeout`.
If you have an authenticated Claude provider, set `guards.content.provider` to its provider ID, remove any Codex
model from `guards.content.model` to use Haiku, and restart. `agent.provider` can stay on Codex.

#### Failure alert and health row

Every failed classification raises one critical `content_classifier_failure` alert: a blocked one, one passed
unscanned under `fail_open`, and an unrecognised label, which always blocks. The alert names the provider, the reason
code and the outcome (`blocked` or `passed unscanned`), never the CLI's output; the full error is in the server log.
Repeats collapse through the alert throttle (`alerts.cooldown_seconds`, `alerts.burst_threshold`) into one summary, so
a classifier failing on every fetch pages once per window. Alerts are off by default (`alerts.enabled: false`) and need
a target; when `alerts.routes` is non-empty, add a `content_classifier_failure` route, or the alert reaches no target.

With or without an alert target, `GET /health` carries a `content_guard` object while the guard is enabled, and the
Health page (`/health-dashboard`) shows it as the Content Guard card. With the guard disabled, neither appears. The row
is kept in memory and starts empty on restart, and a failing classifier does not change the top-level `status`, which
reports the agent worker alone.

| Field | Meaning |
|---|---|
| `provider` | The provider the classifier runs on. |
| `last_pass_at` | ISO-8601 UTC time of the last classification that returned a label, `safe` or not. Absent until one does. |
| `last_failure_at` | ISO-8601 UTC time of the last failed classification. Absent until one fails. |
| `consecutive_failures` | Failures since the last label; a label resets it to 0. |
| `last_failure_reason` | Reason code of the last failure, kept after a pass. Absent until one fails. |

The reason codes are `timeout`, `exit_nonzero` (the CLI exited non-zero, as on a lapsed login), `invalid_label` (an
answer that is not one of the four labels), `spawn` (the CLI could not start), `environment` (the provider's
credential or environment could not be prepared) and `unexpected`. The card's badge reads `failing` while
`consecutive_failures` is above 0, `ok` after a pass, and `no classifications yet` before the first classification.

### Read-Only Sessions

A task or workflow step put in read-only mode admits shell commands from an **allowlist** of commands proven
read-only (`cat`, `grep`, `find`, `test`, `pwd`, read-only `git` subcommands, and similar). Anything the
allowlist does not name is blocked, as is any command carrying a redirect, command substitution, environment
assignment prefix, or `sudo`, any unterminated quote, and any shell input the guard cannot read as a command
string. Quoting is resolved the way a shell resolves it, so `grep 'a|b'` is one command while `echo \" > f \"`
is a redirect.

A command is on the list only if no invocation of it is *intended* to write a file or run another program. That
excludes `awk` and `sed` (they execute shell commands from their program text), `rg` (`--pre` runs a command),
`file` (`-C` writes a compiled magic file), the pagers (`-o` logging, `!` shell escape), and `sort`, `uniq`,
`tree` and `xxd` (each takes an output file). `git` and `find` are admitted with their arguments inspected.

The `git` inspection is a per-subcommand allowlist in two dimensions: only the listed subcommands run, and each
one admits only the flags enumerated for it. A subcommand carrying an unlisted flag blocks, which is what keeps
out flag-carried config writes (`git branch --set-upstream-to=…`, `-uorigin/main`, `--unset-upstream`),
editor-spawning flags (`git branch --edit-description`), flag-carried ref deletion (`git symbolic-ref -d`),
the output-file flag (`git diff --output=…`), the pager-running flag (`git grep -O…`), the flags that turn on a
config-named external program for `git log` and `git show` (`--ext-diff`, `--textconv`, `--show-signature`), and
`--help`, which execs `man` from `PATH`. `-h` blocks with every other unlisted flag. The subcommand must also be
the first argument, so a pre-subcommand global such as `git --exec-path=…` or `git -c core.pager=…` blocks
before the subcommand is read. Subcommands that read when bare and write when given a target carry a non-flag
argument budget: `git branch` and `git remote` admit none, `git symbolic-ref` admits one.

Two shapes are stricter than git's own parser. A flag is matched whole unless it is a long flag with an attached
value, so a short option must be written separated and unbundled – `git log -n 5`, not `-n5`; `git status -s -b`,
not `-sb`. And where a subcommand's positional budget is finite, a value-taking flag must be written attached
(`--contains=HEAD`), since a separate value spends a slot. Both directions fail closed: the command is refused,
never silently reinterpreted.

What this bounds is the `git` command line. It is **not** a bound on what the repository's own configuration can
make git do – `git diff` runs a configured external diff driver or textconv filter by default, and a signed
commit makes `git log` exec `gpg.program`, none of which the command line has to ask for. Nor is it a bound on
flags added by a future git release that the allowlist has not yet seen (those block, which is the intended
failure), or on anything outside the shell surface. Container isolation remains the boundary that does not
depend on argument parsing.

File-writing and memory-writing tools (`file_write`, `file_edit`, `memory_apply`, `memory_observe`) stay
blocked outright. Read-only mode does **not** gate outbound MCP calls or sub-session spawns — a step that
needs those bounded as well must also carry a tool allowlist.

### Guard Editor (Web UI)

Admins can manage guard extensions from the **Settings** page instead of hand-editing YAML. The editor groups the command, file, and network guards and lets you list, add, edit, delete, and test their **extension** fields:

| Guard | Editable extension field |
|-------|--------------------------|
| Command | `extra_blocked_patterns` |
| File | `extra_rules` |
| Network | `extra_allowed_domains` |

Built-in default rules are shown as read-only context — the editor manages extension surfaces only, not the built-in defaults.

How it behaves:

- **Validation is fail-closed.** Malformed regex or conflicting entries are rejected at save time; the previously active guard chain stays in force until a valid change is applied. Saving never weakens the running chain.
- **The tester mirrors the runtime.** Enter a sample command, file path, or URL and the tester evaluates it through the same guard semantics the runtime uses, returning the same verdict class and reason — no approximate preview.
- **Activation is explicit.** A save response separates what became active immediately (hot-reloaded) from what is **pending restart**, and the UI surfaces the distinction so you know when a restart is still required.
- **Admin-gated (fail closed).** Add, edit, delete, and test actions require admin access, enforced server-side. With gateway auth enabled every authenticated session has admin access and unauthenticated requests never reach these routes; with `gateway.auth_mode: none` the local instance acts as the single admin. Requests without admin context are rejected.

Changes persist to the same YAML-backed config (`guards:` block above) that the file-based workflow uses — the editor is a safer authoring front end, not a separate store. Equivalent JSON endpoints back the UI for scripted use:

| Endpoint | Purpose |
|----------|---------|
| `GET /api/config/guards` | Editable extension state plus read-only built-in summary and pending-restart status |
| `POST /api/config/guards/<guard>/<field>` | Append an extension entry |
| `PUT /api/config/guards/<guard>/<field>/<index>` | Replace an entry |
| `DELETE /api/config/guards/<guard>/<field>/<index>` | Remove an entry |
| `POST /api/config/guards/test` | Evaluate a sample input through real guard semantics |

Mutation and test endpoints return `403` for requests without admin access.

## Container Isolation

An agent can write executable configuration inside its mounted repository. Merging or pushing those changes would
carry hooks, provider or MCP settings, workflow files or symlinks beyond the container boundary. Automatic task accept
and workflow promotion/publish therefore hold [execution surface changes](tasks.md#review-workflow) for a person's
review. Host Git in an agent worktree reads the Git location DartClaw recorded for it, not the worktree's own `.git` file, and refuses a worktree directory replaced by a symlink, a worktree whose `.git` was rewritten, replaced or removed, or one that holds a nested repository as a gitlink, so an agent cannot choose a config whose commands host Git would run. Hooks and fsmonitor are disabled for those calls. Filters and diff drivers you configured in the project's own Git config still run when a worktree `.gitattributes` selects them.
The refusal also covers a repository an agent cloned, or a submodule it initialized, inside its worktree: the task
fails with an error naming the worktree and the nested path. These
checks run before each Git command, so a process still running in a container could race them; DartClaw does not yet
mount worktrees in a layout that rules this out. Workspace git sync (`workspace.git_sync`) is off while container
isolation is on, because agents can write the workspace repository it commits.
An operator can accept a held task. Connected workflow approval covers the reviewed Git candidate, operation and
destination. If a later candidate still changes an execution surface, DartClaw asks for a new review. Agent tools
cannot approve these holds.


**Container isolation is opt-in.** Turn it on in the config file:

```yaml
container:
  enabled: true
```

With isolation on, `dartclaw serve` selects a container runtime once at startup (`docker`, then `podman`) and runs
agent execution in containers. If the host cannot isolate, startup fails with the cause named and nothing runs on the
host instead. A config with no `container:` section, or with `enabled: false`, runs agents on the host in advisory mode
(see [Pragmatic Mode](#pragmatic-mode)), and `serve` runs no runtime probe.

| `container.enabled` | Host with a runtime | Host without one |
|---|---|---|
| unset (default) or `false` | advisory mode | advisory mode |
| `true` | isolated | **startup fails** — a request for isolation is refused, never downgraded |

Every startup refusal under `true` is fatal: no runtime, an engine architecture no bridge binary ships for, an
undeliverable bridge, or a default provider with no credential a container can use. A container cannot use the
`claude` or `codex` CLI login on the host, so isolating the default provider needs a credential DartClaw can present: a
Claude setup-token stored with `dartclaw auth claude`, `ANTHROPIC_API_KEY`, or the Codex equivalent. `dartclaw doctor`
reports each of these before `serve` as a `fail`; with isolation off its container rows are `skip`. A `container`
value for `agent.execution`, `agent.agents.<id>.execution` or `tasks.execution` without `container.enabled: true` is
refused when the config loads.

The key means the same in every lane: the zero-server `dartclaw workflow run --standalone` and the other
`--standalone` verbs isolate only under `container.enabled: true` too.

With isolation on, which needs a POSIX host, DartClaw runs the packaged `claude` or `codex` binary inside a container
with:
- `network:none` -- no direct internet access
- Capability drops (`--cap-drop ALL`)
- Read-only root filesystem
- Host-mediated egress over framed `docker exec` pipes for `provider`, granted `mcp` tools and `registry` for `workspace` only. The container holds no credential.
- Mount allowlist for workspace files. The data directory as a whole, with its credentials, logs, sessions and gateway
  token, is never mounted; only DartClaw-owned subdirectories are. When `serve` runs from the data directory (as
  `dartclaw service install` sets it up), it works in the workspace directory instead, with no local repository and
  nothing at `/project`, and a mounted directory that contains the data directory shows it empty. Agents can write the
  workspace's `.git/`, so the workspace is never a project repository: register a project for worktree tasks and
  workflows, and keep local-path projects outside the workspace and every agent workspace. `serve` logs one INFO line for each directory it substitutes, leaves out
  or masks.

ACP agents have no container execution: DartClaw mediates no provider credential or host capability for an ACP client,
so ACP registrations run on the host only and a container-requiring registration is rejected at startup.

Container isolation is unavailable on native Windows even when Docker is installed. Its per-authority pipes and
owner-only generated state require POSIX facilities, so `container.enabled: true` fails closed and directs
the operator to a POSIX host or WSL. See the [Windows capability matrix](windows.md#capability-matrix).

### Language Toolchains in the Agent Image

The default `dartclaw-agent:latest` image contains the provider CLIs, git and curl, with no language toolchain.
DartClaw itself needs none of these recipes; they are for the projects agents work on. Extend the image with the
toolchain your project needs. These recipes copy exact versions from the official language images; pin and update
those versions for your project.

Dart (`dart.Dockerfile`):

```dockerfile
FROM dartclaw-agent:latest
USER root
COPY --from=dart:3.14.0-sdk /usr/lib/dart /usr/lib/dart
# Login shells reset PATH; expose the SDK in their standard search path too.
RUN ln -s /usr/lib/dart/bin/dart /usr/local/bin/dart
# Dart initializes ~/.dart-tool even when analytics is suppressed.
ENV DART_SDK=/usr/lib/dart \
    PATH="/usr/lib/dart/bin:${PATH}" \
    PUB_CACHE=/var/cache/dartclaw/pub-cache \
    HOME=/tmp
USER dartclaw
```

Node (`node.Dockerfile`):

```dockerfile
FROM dartclaw-agent:latest
USER root
RUN apt-get update && apt-get install -y --no-install-recommends libatomic1 libstdc++6 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=node:24.22.3-bookworm-slim /usr/local/ /usr/local/
ENV PATH="/usr/local/bin:${PATH}" \
    NPM_CONFIG_CACHE=/var/cache/dartclaw/npm-cache
USER dartclaw
```

Python with pip and uv (`python.Dockerfile`):

```dockerfile
FROM dartclaw-agent:latest
USER root
RUN apt-get update && apt-get install -y --no-install-recommends libbz2-1.0 libffi8 liblzma5 libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=python:3.14.9-slim-bookworm /usr/local/ /usr/local/
COPY --from=ghcr.io/astral-sh/uv:0.13.6 /uv /uvx /usr/local/bin/
RUN ldconfig
# uv uses the image's Python; the cache volume is another filesystem than the worktree.
ENV PIP_CACHE_DIR=/var/cache/dartclaw/pip \
    UV_CACHE_DIR=/var/cache/dartclaw/uv \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    HOME=/tmp
USER dartclaw
```

Rust with Cargo (`rust.Dockerfile`):

```dockerfile
FROM dartclaw-agent:latest
USER root
# Cargo links test binaries with the system C toolchain.
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*
COPY --from=rust:1.99.0-slim-bookworm /usr/local/rustup/toolchains/ /usr/local/rustup/toolchains/
RUN ln -s /usr/local/rustup/toolchains/*/bin/* /usr/local/bin/
# Cargo has no environment setting for source replacement; its upward config
# search reaches /.cargo from any working directory. The route is DartClaw's
# `crates` record.
RUN mkdir /.cargo && printf '%s\n' '[source.crates-io]' 'replace-with = "dartclaw-mirror"' \
    '[source.dartclaw-mirror]' 'registry = "sparse+http://127.0.0.1:8082/crates/"' > /.cargo/config.toml
ENV CARGO_HOME=/var/cache/dartclaw/cargo \
    HOME=/tmp
USER dartclaw
```

Cargo reads its registry replacement only from a `config.toml`, so this recipe writes one to `/.cargo/config.toml`,
outside the cache volume, naming the mirror's `crates` route. That route name is a contract between the recipe and the
`crates` record: a record that renames its routes needs a matching `config.toml`. The index's `config.json` names
`https://static.crates.io` as the download host; the mirror rewrites it to the `crates-dl` route.

Go (`go.Dockerfile`), which needs the `go` record enabled (below):

```dockerfile
FROM dartclaw-agent:latest
USER root
COPY --from=golang:1.26.9-bookworm /usr/local/go /usr/local/go
# Login shells reset PATH; expose the toolchain in their standard search path too.
RUN ln -s /usr/local/go/bin/go /usr/local/go/bin/gofmt /usr/local/bin/
# /tmp is noexec, so test binaries are built under the cache volume.
ENV CGO_ENABLED=0 \
    GOPATH=/var/cache/dartclaw/go \
    GOMODCACHE=/var/cache/dartclaw/go/pkg/mod \
    GOCACHE=/var/cache/dartclaw/go/build \
    GOTMPDIR=/var/cache/dartclaw \
    HOME=/tmp
USER dartclaw
```

Build the stock image from the DartClaw checkout, then your chosen recipe from the directory holding its Dockerfile:

```bash
docker build -t dartclaw-agent:latest docker/
docker build -t my-dart-agent:1 -f dart.Dockerfile .
# Or: node.Dockerfile, python.Dockerfile, rust.Dockerfile or go.Dockerfile.
```

Build first, then select the image and start DartClaw:

```yaml
container:
  enabled: true
  image: my-dart-agent:1
```

A missing custom image fails startup and `dartclaw doctor` names the build command and this section. Only the
missing default `dartclaw-agent:latest` is built automatically from `docker/`.

The recipes preserve uid 1000 and the provider CLIs' `PATH`. The root filesystem is read-only and a container's `/tmp`
is a 100 MiB `noexec` tmpfs, so image `ENV` points package caches, and Go's `GOTMPDIR`, at `/var/cache/dartclaw`.
Each `workspace` container gets an anonymous volume there: writable and executable for uid 1000, and removed with the
container. The stock image creates the directory owned by uid 1000, which a new volume copies; a custom base image
must do the same, and must not put files a recipe needs inside it, because only an empty new volume receives the
image's contents. `restricted` containers get no volume and see the directory read-only. The volume has no size cap; a
dependency tree that fills the host disk fails the install. `HOME=/tmp` holds first-use state such as Dart's
`~/.dart-tool`. DartClaw still selects provider homes explicitly. Install SDKs at image build time.

When a build or test binary is missing, workspace task prompts tell the agent to stop, name the binary and refer here
and to `container.image`, without installing it. Each task, and so each workflow step, runs in a new container whose
cache volume starts empty, so a checkout resolved in an earlier step points into a cache that is gone. Workspace task
prompts therefore also tell the agent to run the project's dependency install online through the
[package registry mirror](#package-registries) before building or testing, never offline.

Git does not run inside a container: a task worktree's gitlink names a host path that no profile mounts, and DartClaw
runs every Git operation on it from the host. A container task in a worktree is told not to run `git`, that DartClaw
commits its file changes after it finishes and does any push or pull request itself, and that it has no diff to read.

Workflow `type: bash` steps always run on the host, so while workflow steps run in containers a bash step that would
run in an agent's checkout or worktree fails before it starts, with an error naming the cause: in that workspace it
would run code the contained agent wrote, such as a test suite, outside the container. A bash step in a workflow
without a project still runs, in `<data_dir>/workspace`. The refusal lifts once bash steps can run in a container.

### Package Registries

A workspace container has no direct network access. Dependencies come through the host's read-only `registry`
surface, a mirror on the container's `http://127.0.0.1:8082`. Each ecosystem is a `container.registries.<name>` record
in the instance config: the origins the host pins, each under its own mirror route, the client variables a `workspace`
container gets (`{mirror}` expands to `http://127.0.0.1:8082`), and the JSON metadata whose URLs the host rewrites onto
the mirror. DartClaw ships these built-in records:

| Record | Enabled | Routes → pinned origins | Client variables | JSON rewritten |
|---|---|---|---|---|
| `pub` | yes | `pub` → `https://pub.dev` | `PUB_HOSTED_URL={mirror}/pub` | `/api/packages/` (`application/json`) |
| `npm` | yes | `npm` → `https://registry.npmjs.org` | `npm_config_registry={mirror}/npm/`, `npm_config_audit=false` | none |
| `pypi` | yes | `pypi` → `https://pypi.org`; `pypi-files` → `https://files.pythonhosted.org` | `PIP_INDEX_URL={mirror}/pypi/simple/`, `UV_DEFAULT_INDEX={mirror}/pypi/simple` | `/simple/` (`application/vnd.pypi.simple.v1+json`) |
| `crates` | yes | `crates` → `https://index.crates.io`; `crates-dl` → `https://static.crates.io` | none (the recipe's `config.toml`) | `/config.json` (`application/octet-stream`) |
| `go` | no | `go` → `https://proxy.golang.org`; `gosum` → `https://sum.golang.org` | `GOPROXY={mirror}/go`, `GOSUMDB=sum.golang.org {mirror}/gosum`, `GOTOOLCHAIN=local` | none |

The host accepts GET and HEAD only, strips credential headers in both directions, follows redirects only within the
answering record's pins, and audits each request with its path and query. npm's trailing slash lets bun resolve the
registry too. npm's default `replace-registry-host` routes tarball downloads through the mirror and keeps public URLs
in `package-lock.json`; npm audit uploads are disabled. `restricted` gets neither the registry variables nor the pipe.
Artifacts beyond the 64 MiB response cap fail visibly.

`go` ships disabled because `proxy.golang.org` fetches any module path it is asked for, so an enabled `go` record lets
the container make the proxy contact hosts it chooses. Turn it on with an entry that carries only `enabled`:

```yaml
container:
  registries:
    go:
      enabled: true
```

An entry carrying only `enabled` toggles the built-in of that name, so `npm: {enabled: false}` turns npm off. An entry
with any other field replaces the record of that name whole, keeping no field of the built-in, or adds a new
ecosystem. A replacing or added record is enabled unless it says `enabled: false`:

```yaml
container:
  registries:
    hex:
      upstreams:
        - route: hex
          origin: https://repo.hex.pm
      env:
        HEX_MIRROR: "{mirror}/hex"
```

Startup refuses an invalid record, naming its path: an origin that is not exact `https` with a host name (userinfo, a
path, query, fragment or IP literal), a route that is not one lowercase segment or repeats another enabled record's,
an `env` key that is not a POSIX name or that another enabled record sets (keys compare case-insensitively), a
`rewrite_json` route the record does not define, a record with no upstreams, or a variable DartClaw sets in the
container itself, such as `ANTHROPIC_BASE_URL` or `CODEX_HOME`. A disabled record is held to type checks only.
`container.registries` is read only from the instance config at startup; the API and CLI cannot write it.

**A pinned origin is an exfiltration channel you choose.** A record's pins give the container GET access to that
origin: the path, query and non-credential headers of every request reach it. That is safe for a single-tenant package
registry, and an exfiltration path for GitHub, object storage, a CDN or JitPack. DartClaw cannot judge an origin, so
the operator who adds one owns that choice. The IP-literal rule refuses literal addresses only: a host name that
resolves to a loopback, private or cloud-metadata address, such as `localhost`, is accepted and reached.

Maven, RubyGems, NuGet and Hex have no built-in record: they can be added as records like the one above, but no
fixture has proven them. Composer, Gradle, Poetry, SwiftPM and CocoaPods are unsupported: they fetch from GitHub,
fetch over git (which needs POST), or have no global mirror setting. Private and authenticated registries and
path-prefixed mirrors (Artifactory, Nexus) are out of scope, because pins are origins and carry no credentials.

A containerized `dart pub get` ignores a committed `pubspec.lock` whose hosted `url` names `https://pub.dev`
instead of the mirror, writes one naming `http://127.0.0.1:8082/pub/`, and re-resolves dependencies, possibly to newer
versions. `uv` likewise writes mirror URLs into `uv.lock`, so `uv sync --locked` fails on a lockfile written outside
the container. These lockfile changes are an accepted consequence of the mirror.

### Hardening the primary agent for untrusted channels

When a channel delivers untrusted content to the primary lane, tighten the default posture: set `agent.execution:
container` with `container.enabled: true` so the primary runs isolated instead of on the host — the config is
refused at load if the first is set without the second, rather than silently falling back to the host; put
`scheduling.mutation.approval: operator` in place so a chat turn can still ask for a scheduled job but cannot write
`scheduling.jobs` until you approve it on the Scheduling page (see [Scheduling § Operator approval for tool writes](scheduling.md#operator-approval-for-tool-writes));
withhold any other tools the deployment does not need with `agent.disallowed_tools`; and gate senders with
`channels.<x>.dm_access: allowlist`. On the host the primary runs as the login user, so every CLI and keychain-backed
credential that user can reach is reachable through the shell tool, and `NetworkGuard` sees URLs in the command text,
not what a binary connects to.

```yaml
agent:
  execution: container

scheduling:
  mutation:
    approval: operator

channels:
  signal:
    dm_access: allowlist
```

The stricter alternative is to withhold the tool outright — `agent.disallowed_tools: [schedule_upsert]` — which
loses chat-driven scheduling entirely. The server logs a startup warning naming this section when a channel is
enabled, the primary runs on the host, and `agent.disallowed_tools` is empty.

### Channel exposure warnings

Startup and `dartclaw doctor` report these configurations on enabled channels:

- **Group row without an agent.** The warning names the `group_allowlist` key and row ID. Its turns run as the primary
  agent on owner memory. Bind the row to a declared logical agent.
- **One agent bound to different domain sets.** The warning names the agent and every binding involved, including
  bindings on other channels. Its private memory can carry answers between those rows. Bind one agent per domain set.
  An omitted `domains` key and `domains: []` are different sets for this check.
- **Filtered row bound to an agent on the host or with limited guard mediation.** The warning names the agent, row and
  each reason. Host file tools can read knowledge files directly. Codex approval other than `on-request` limits
  interception, and ACP's host guard sees only reverse calls and permission requests. Run the bound agent in container
  `workspace` execution with a guard-mediated provider.
- **Open access on a channel with a filtered row.** The warning names the open `dm_access` or `group_access` key.
  Conversations outside the allowlist read shared records as the owner. Set that key to `allowlist`.
- **Slack history feed channel without labels.** The warning names the channel under
  `channels.slack.history_feed.channels`. Its evidence records will be invisible to filtered readers. Set domains on
  the feed entry or let it inherit domains from the matching `group_allowlist` row.

The knowledge read authority filters knowledge tools. To close direct file-tool reads of the owner's knowledge files,
enable container isolation and use `execution: container` with `security_profile: workspace` for the bound agent.
The container mounts the agent's workspace, keeping the owner's shared source files outside that mount. Use a
guard-mediated provider such as Claude with guards enabled.

The warnings appear in the `channels.exposure` row in [Doctor](cli-reference.md#doctor). A warning leaves the
configuration usable and the doctor's exit code depends on its other checks.

### Recovery After an Abnormal Exit

Every container carries `dartclaw.data-dir=<data dir>`, carrying the data-dir string verbatim. With container
isolation enabled, startup reclaims containers bearing this data dir's label after the runtime answers and before
image checks. Graceful shutdown sweeps again after releasing all leases. Each reclaim logs a warning and removes
that container's generated state. Runtime failures warn without preventing startup or shutdown; a later startup can
retry cleanup. There is no periodic or prefix-based sweep. **Two servers must not share a data dir.**

Containers from older releases have no label and are never reclaimed automatically. Once, list the old containers
with `docker ps -a --filter name=dartclaw-<hash>-`, inspect the names, and remove only those you own with
`docker rm -f <container-name>`. Use `podman` instead when that is your runtime. Containers labelled for another
data dir are left alone, and a disabled container posture performs no sweep.

### File Ownership on Native Linux

The container image runs its agent process as uid 1000, and on native Linux Docker, bind-mount file ownership passes
through verbatim. DartClaw aligns the per-execution host directories it mounts (generated state, artifacts) to uid 1000
with a best-effort `chown` — a no-op when the service already runs as uid 1000 (the default first user on most
distributions). This is the standard bind-mount uid-mismatch constraint every containerized tool shares, not a
DartClaw-specific one; Docker Desktop on macOS/Windows masks it entirely through its own uid remapping.

Running the service as a **dedicated non-1000 user** (for example a `dartclaw` system account) therefore needs one of:

- **root or `CAP_CHOWN`** for the service process, so the alignment `chown` succeeds, or
- **rootless / userns-remapped Docker**, where the daemon maps container uid 1000 into the service user's subordinate
  uid range — this works with zero extra privileges and is the recommended unprivileged posture.

Without either, containerized executions fail on their mounted state and artifact directories. The alignment is
best-effort by design (a failed `chown` is logged, never fatal) so uid-remapped daemons are unaffected.

### Pragmatic Mode

Without container isolation, guards serve as the primary security boundary. This is suitable for personal use on a
trusted machine, but it is not isolation parity. What advisory mode does and does not cover is stated per provider: on
Codex, host-tool interception is bounded by the configured approval mode, so guards see what that mode routes for
approval and nothing else. With containers off, `serve` logs a startup warning that container isolation is disabled,
the agent has full host access, and guards are the only security boundary; it links back here. To leave advisory
mode, set `container.enabled: true`.

Container isolation costs the agent no host tool it reaches on the host lane: a containerized primary agent is granted
the same bridged MCP surface (web, memory, and the task, review and binding tools) minus the session-spawning tools,
which are excluded on both lanes. An agent's explicit `context_research` grant carries across the same way. Tools with
no canonical mapping — `kg_*`, `onboarding_complete` and the outbound MCP adapters — are unreachable from a container.

### Emergency Stop Without a Channel

Stopping every running turn and task does not require a chat channel:

```bash
dartclaw stop                       # cancels all active turns and running/queued tasks
curl -X POST http://localhost:3333/api/emergency-stop -H "Authorization: Bearer $DARTCLAW_TOKEN"
```

Both go through the same sequence a channel `/stop` runs, emit the same `EmergencyStopEvent`, and are gated exactly as
the admin-only configuration and guard mutations above: a request without admin context is refused with `403` and
cancels nothing. **What "admin context" means follows `gateway.auth_mode`**, and this endpoint is no exception — with
gateway auth enabled it means an authenticated session or a bearer token, so an unauthenticated request is refused;
with `gateway.auth_mode: none` the local instance *is* the single admin, so a loopback request needs no credential.
That is the same trade the no-auth mode makes for every other mutating route, and it is why no-auth deployments belong
on loopback. The recorded caller is derived from how the request authenticated, never from anything the caller states
about itself.

## HTTP Authentication

The web UI and API support token-based and cookie-based authentication:

```yaml
gateway:
  auth_mode: token    # token | none
  token: ${DARTCLAW_TOKEN}
```

`${VAR}` references resolve at startup. If the variable is unset, DartClaw treats `gateway.token` as absent rather than
as an empty token — it warns, falls back to the generated `gateway_token` file in the data directory, and refuses a hot
reload of the unresolved value. See [Configuration](configuration.md#status-and-token-commands).

### CSRF and same-origin protection

Cookie-authenticated browser sessions are defended against cross-site request forgery in depth, not by a single control:

- **`SameSite=Strict` session cookies** keep the cookie off cross-site requests, so a forged cross-origin request arrives unauthenticated. This is the primary defense and needs no CSRF tokens — strong, but not treated as absolute.
- **Same-origin Origin/Host check.** For unsafe methods (POST/PUT/PATCH/DELETE) on cookie-authenticated requests, the server compares the request's `Origin` (or `Referer`) authority against its own `Host` and returns **403** on mismatch or when neither header is present. No-auth local-admin writes additionally require both the configured server host and request `Host` to be literal loopback hosts; matching non-local `Origin` and `Host` values are rejected. Origin-less loopback API clients remain supported. API clients using a Bearer token are exempt.
- **Security headers.** Every response carries a strict `Content-Security-Policy` (including `form-action 'self'` and `frame-ancestors 'none'`), plus `Referrer-Policy: no-referrer`, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, and HSTS when `gateway.hsts` is enabled.

## Host-Mediated Provider Credentials

Provider credentials stay on the host. A containerized agent never receives an API key, a login file, or a reusable
token – it is given a loopback endpoint, and the host decides what that endpoint reaches and what authentication it
carries. The container keeps `network:none`, so this mediated path is its **only** way to a provider.

### How It Works

```
Container (network:none)                          Host
┌────────────────────────────┐             ┌───────────────────────┐
│                            │             │                       │
│  claude / codex binary     │             │  HostGateway          │
│    endpoint:               │             │    one authority per   │
│    http://127.0.0.1:8080   │             │    live execution      │
│          │                 │             │          │            │
│          ▼                 │             │          ▼            │
│  dartclaw-bridge           │ docker exec │  Provider adapter     │
│    (read-only, host-owned) ├──── -i ────►│    pins the upstream  │
│                            │  stdio pipe │    injects the key    │
│                            │             │          │            │
└────────────────────────────┘             │          ▼            │
                                           │  api.anthropic.com /  │
                                           │  api.openai.com /     │
                                           │  chatgpt.com backend  │
                                           └───────────────────────┘
```

1. Each live container authority gets its own container and its own bridge processes. Nothing is shared between
   executions, and nothing survives one.
2. The host objects the mediation path adds are the **read-only** `dartclaw-bridge` executable, a writable per-authority
   generated-state directory mounted at `/home/dartclaw/.dartclaw` (the container's home for generated client
   configuration, deleted with the authority), and – only for an execution that writes durable artifacts – a writable
   host-owned directory mounted at `/artifacts`. There is no socket mount, no published port, and no network attachment.
3. The bridge listens on container loopback and forwards bounded, framed traffic to the host over the `docker exec -i`
   pipe the host opened. It chooses no destination and holds no credential.
4. `workspace` also gets a separate `registry` pipe on loopback port 8082 for public packages. It accepts GET/HEAD
   only to the exact origins the enabled `container.registries` records pin, each on its own route (for example
   `https://pypi.org` and `https://files.pythonhosted.org` for `pypi`), strips credential headers in both directions,
   and audits each routed request, with its query, and each refusal.
   Policy refusals name the ecosystem and rule. Shared framing, capacity and late streamed-cap failures keep
   generic bridge reasons.
   `restricted` has no registry access.
5. On the host, the provider adapter bound to its pipe pins the upstream origin, drops any client-supplied credential header,
   and injects the host-held credential before forwarding over HTTPS. The answer is filtered the same way on the way
   back: the pipe is the only channel into the container, so credential-bearing response headers (`authorization`,
   `x-api-key`, `proxy-authenticate`, `set-cookie`) are dropped before anything is written back — an upstream or error
   page that reflects a request header would otherwise hand the host's credential into the boundary.

### Authentication Modes

**Subscription authentication is the default for both providers, on both execution boundaries.** When a subscription
credential is stored, DartClaw presents it; an API key is used when no subscription credential is present, and stays a
fully supported choice you can select explicitly. Exactly one credential is presented upstream per execution.

| Provider | Host mode | Container mode |
|----------|-----------|----------------|
| **Claude** | The stored `setup-token` is passed to the real `claude` CLI as `CLAUDE_CODE_OAUTH_TOKEN`; the CLI makes its own calls | The host adapter injects `Authorization: Bearer <setup-token>` plus `anthropic-beta: oauth-2025-04-20`, drops any client-supplied auth header, and pins `api.anthropic.com`. The container holds no credential |
| **Codex** | The real `codex` CLI runs against DartClaw's dedicated `CODEX_HOME` and owns refresh in that store | The host adapter re-pins the upstream to `https://chatgpt.com/backend-api/codex` and injects `Authorization: Bearer <access token>` plus `ChatGPT-Account-ID`, read from the dedicated store per request |
| **Either, on an API key** | The key is injected into the harness subprocess environment | The adapter injects `x-api-key` (Claude, `api.anthropic.com`) or `Authorization: Bearer` (Codex, `api.openai.com`) |

The Codex host row covers every host lane: the interactive and workflow lanes a running `dartclaw serve` owns, and a
standalone `dartclaw workflow` run outside the server. All of them spawn the vendor CLI against the dedicated
`CODEX_HOME`, never your own `~/.codex` login.

The container boundary is unchanged by this. A containerized execution still runs with `network:none` and still holds no
credential in its environment, filesystem, arguments, or generated configuration – only *which* credential the host
injects on the outbound leg, and which upstream it is pinned to, differ between subscription and API-key mode.

> **Note – container-mode Claude on a subscription.** The raw-`Authorization: Bearer` `setup-token` path is verified
> against a real token: Anthropic accepted a stored `setup-token` presented as a raw Bearer under the
> `oauth-2025-04-20` beta (pre-ship gate, 2026-08-17). There is no runtime `x-api-key` fallback: the Anthropic adapter selects its
> header from the resolved credential mode alone, so an upstream refusal fails the turn rather than silently degrading
> to a key. A 401 or 403 answered to a subscription turn is treated as the credential itself being refused — the
> container is told why, the execution's container is destroyed, and the provider is marked `reauth-required` — rather
> than being forwarded as a bare 401. Host-mode Claude is unaffected.

The containerized Codex home is created fresh for each execution, contains only generated client configuration, and is
deleted when the authority is released. The host's `~/.codex/` is never mounted or copied: a logged-in Codex will
forward its saved bearer even when the client is told not to authenticate, so the only safe container home is one that
was never seeded.

### Setting Up Subscription Authentication

DartClaw keeps its own credential stores. When it resolves a subscription credential it takes the one in its own store,
and it never writes back to your personal `~/.claude` or `~/.codex` login. (Two paths still *read* your own login: the
startup auth-status probe, and `providers.codex.use_system_codex_home: false`, which seeds an isolated home from
`~/.codex/auth.json`.) Store a credential per provider:

```bash
# Claude – issue a setup token with the vendor CLI, then hand it to DartClaw over stdin
claude setup-token
dartclaw auth claude          # prompts with hidden input, or accepts the token piped on stdin
```

`dartclaw auth claude` takes no argument. A token passed on a command line lands in your shell history and in the
process list, so the command refuses positional arguments and reads the value only from stdin.

```bash
# Codex – DartClaw runs the vendor login against its own home
dartclaw auth codex           # runs `codex login` with CODEX_HOME set to DartClaw's dedicated store
```

**Addressing the right instance.** The store is derived from `data_dir`, so `dartclaw auth` must resolve the same one
`dartclaw serve` reads. Pass the global `--config` for the instance's YAML, and `--data-dir` whenever `serve` is started
with a `--data-dir` that overrides the YAML value:

```bash
dartclaw --config /etc/dartclaw/dartclaw.yaml auth claude --data-dir /var/lib/dartclaw
```

A credential written against a different `data_dir` is invisible to the server, which refuses the provider as if none
were stored – the refusal names the directory it searched, so compare that against the path `dartclaw auth` printed.

**Where credentials live.** Both stores sit under the instance data directory (`~/.dartclaw` by default, or
`$DARTCLAW_HOME` / the configured `data_dir`):

| Provider | Path | Written by |
|----------|------|------------|
| Claude | `<data_dir>/credentials/claude/setup-token.json` | DartClaw, atomically (temp file + rename) |
| Codex | `<data_dir>/credentials/codex/` – used as `CODEX_HOME`, holding the vendor's own `auth.json` | The `codex` CLI |

**What the dedicated Codex home carries.** It isolates the *credential*, not your Codex capabilities. Alongside the
vendor's `auth.json` and DartClaw's generated `config.toml`, the host lane mirrors the `[plugins.*]` tables,
`plugins/cache`, and `skills` from the operator Codex home selected by `CODEX_HOME`, falling back to `~/.codex` when
that variable is unset. A Codex plugin is enabled by the home it runs in, so without this a stored subscription would
resolve none of your plugins and any workflow step referencing a provider-side skill – every built-in workflow
references `andthen:*` – would fail its preflight.

This capability mirror never copies `auth.json` from the source home. The dedicated destination keeps the credential
created and refreshed there by `dartclaw auth codex`; this is separate from the explicit
`providers.codex.use_system_codex_home: false` lifecycle, which can seed a temporary isolated home from the operator
login. The mirror is refreshed whenever a worker or CLI probe prepares the dedicated home, so an uninstalled plugin
loses both its table and mirrored files on the next run. DartClaw skips symlinks inside mirrored payloads and requires
canonical source, destination, staging, swap, retirement, and pruning paths to stay within their expected homes.

DartClaw prunes only what it mirrored – recorded in `.dartclaw-mirror.json` in the store – so anything you install
into the dedicated home directly (`CODEX_HOME=<store> codex …`) stays. If the source `config.toml` uses TOML that
DartClaw cannot split with certainty, it mirrors nothing that run and logs a warning rather than splicing a half-read
config.

Containerized execution is deliberately excluded: its home is never seeded and carries only generated client
configuration, which is the boundary container mode exists to keep.

On POSIX hosts, store directories are created `0700` and the Claude token file is written `0600`, owner-only. Windows
has no equivalent step – the store inherits the data directory's ACLs, so restrict that directory yourself. Credential
values never enter logs, `dartclaw status`, or the audit journal.

**Collision refusal.** If a dedicated store path resolves onto one of your interactive login stores – `~/.claude`,
`~/.codex`, or wherever `CLAUDE_CONFIG_DIR` / `CODEX_HOME` points – DartClaw refuses to open it rather than share a
store with a second writer, and names the two colliding paths. Point `data_dir` – or `CODEX_HOME` / `CLAUDE_CONFIG_DIR`
– somewhere distinct.

**Renewal.** A Claude `setup-token` is static and lasts about a year: re-run `claude setup-token` and
`dartclaw auth claude` before it lapses; DartClaw starts warning 30 days out. Codex rotates its own token in the
dedicated store, but its refresh token goes stale eight days after the last write – re-run `dartclaw auth codex` then,
and note the warning window is only the last 48 hours of that, so a Codex instance left idle for more than a week needs
a re-login. Each command prints the store it used, and `dartclaw auth claude` also prints the derived expiry date.

**Fail-closed admission.** An absent, expired, or refresh-failed credential is refused with a remediation naming the
exact command to run, and a forced `auth` selection is never silently satisfied with the other credential type. The
refusal lands at execution admission – container-authority registration or host-worker startup – before any turn runs.
Startup validation treats the **default** provider strictly: an unsatisfiable credential there stops `dartclaw serve`.
For a **secondary** provider startup only warns – but admission still refuses, so the first task, schedule, or logical-
agent session that needs it fails with the same remediation instead of running on something else.

A host-mode turn falls through to the agent binary's own login – Claude's `claude auth login`, Codex's `~/.codex`, or
whatever an ACP agent authenticates with – in exactly three cases: when you have forced nothing (`auth: auto` with no
credential configured, so DartClaw presents nothing and the CLI authenticates itself); when `credentials_required: false`
skips the gate outright; and when the provider is a registered ACP agent (`harness.acp.agents.<id>`), which is never
refused on credential grounds whatever its `auth:` says – including a forced `subscription` or `api_key`. An ACP agent
is also **credential-isolated**: it receives no DartClaw-managed provider credential at all – not a subscription token,
which is never forwarded to a third-party client, and not `credentials.anthropic`/`credentials.openai` – unless its
registration names one explicitly with `harness.acp.agents.<id>.credential` (an API-key entry only). `model_provider`
routes and validates; it selects no credential. Otherwise the agent authenticates itself from its own configuration,
keyring, or login, as with other ACP hosts. Outside those, a forced `auth: subscription` or `auth: api_key` is never rescued that way. So configure the
credential you intend rather than relying on the fall-through. See
[Configuration § Provider authentication](configuration.md#provider-authentication) for the selection key.

### Choosing Between Subscription and API Key

A subscription credential is convenient and needs no metered API account, but it is a materially broader credential than
a scoped API key. Read this before making subscription the credential your deployment runs on.

- **Host-mode exposure.** The container boundary protects container mode only. In host mode the credential is present to
  the agent's own subprocess – Claude as `CLAUDE_CODE_OAUTH_TOKEN` in its environment, Codex as the dedicated
  `CODEX_HOME` on disk. Non-bypass host Claude runs retain subprocess environment scrub, including `dontAsk`: the
  requested mode uses native `default` with prompts `none` while `PreToolUse` guards still run. A child tool does not
  inherit the provider key through the CLI environment, but host execution is not an OS isolation boundary. A CLI
  rejecting `--permission-prompts none` refuses the turn; install a compatible CLI or select another mode. Container
  workers instead carry only a placeholder key with scrub `0`, under their separate host-mediated boundary. **Use an API key for
  host-mode deployments running less-trusted agents**: losing a scoped, individually revocable key is a far smaller
  event than losing a year-long full-account token.
  The [bounded workflow example](workflows-reference.md#onfailure-and-onerror-policies) shows how this permission
  posture composes with token availability and recovery policy.
- **Blast radius.** A subscription Bearer authenticates as your whole account, is long-lived (~1 year for Claude), and
  is harder to revoke than a scoped API key. Container isolation and execution-scoped authorities bound the window, but
  a compromise anywhere drives calls under the broader credential. Choose an API key when you want least privilege or
  independent revocation and billing.
- **Terms-of-service residual on the container path.** Host-mode Claude runs the real CLI, which is the vendor-sanctioned
  path. Container mode instead replays the token directly as a Bearer. DartClaw treats that form as permitted by
  equivalence to the sanctioned Agent SDK path, but no primary source names it – and on a container-enabled deployment,
  container is the default boundary. **An API key is
  the ToS-conservative choice** and carries no such ambiguity. If the provider refuses the mediated form, the turn fails
  with that rejection; DartClaw does not quietly retry under a different credential. Switch that provider to
  `auth: api_key`, or give the affected agents `execution: host`.
- **The Codex backend contract is not pinnable.** Container-mode Codex depends on the ChatGPT backend's Bearer contract,
  which lives server-side at `chatgpt.com`. The container image pins the `codex` *binary*, not that behavior, so a
  server-side change can break container-mode Codex regardless of the pinned binary. DartClaw detects a contract break
  as a signature distinct from expiry and alerts on it separately, but the fallback is an API key.
- **Subscription usage limits.** Subscription traffic draws on your plan's rate and usage limits rather than metered API
  capacity, and the available model set differs from the platform API. A `429` is a usage condition, not a credential
  fault – for Codex it is classified as one, so hitting a plan limit does not report as an expired credential.

For production deployments, an API key managed by the service environment or a secret manager remains the most
predictable choice: it is scoped, individually revocable, independently billed, and free of the container-path ToS
residual.

### Credential Health

DartClaw probes credential health hourly and on startup, and surfaces it in three places: per-provider cards on
`/settings`, the same fields as JSON on `GET /api/providers`, and – whenever health is degraded – a warning line on the
`serve` process's stderr, written whether or not an alert target is configured (raising `logging.level` above `WARNING`
suppresses it like any other warning). Degradation also raises a routed alert
(nearing expiry and refresh failure as warnings; required re-authentication and a broken mediation contract as
critical). See [Web UI and API § Provider credential health](web-ui-and-api.md#provider-credential-health).

### HTTP Embedding Trust Boundary

Built-in hybrid search uses the managed in-process model unless an operator explicitly sets
`search.embedding.provider: http` with a non-empty `search.embedding.model` and an absolute
`search.embedding.endpoint`. DartClaw never selects HTTP because the local model is missing or fails.

An HTTP embedding request sends raw query or document text to the configured endpoint in the OpenAI-compatible `input`
field. That content leaves DartClaw and is subject to the endpoint operator's access, retention, and residency policies.
The endpoint owns model-specific preprocessing; DartClaw does not apply local EmbeddingGemma prefixes or infer behavior
from the configured model name.

`search.embedding.credential` may name a generic API-key credential from the named store. DartClaw resolves it on the
host and presents it as a bearer credential without logging or serializing the value. The endpoint cannot contain
userinfo, a query, or a fragment. A credential requires HTTPS except for literal loopback, and non-loopback access is
checked by the runtime network policy before the request. Search results and inspection diagnostics do not contain the
credential or stored vectors.

### Named Credential Storage

`dartclaw secrets set <name> --type api-key|github-token` writes one owner-only JSON file per name under
`<data_dir>/credentials/named/`. A stored entry resolves as `credentials.<name>` at every config load, so a secret
never has to appear in `dartclaw.yaml` or in a service unit that `dartclaw service install` will regenerate. See
[CLI Reference § Secrets](cli-reference.md#secrets) for the commands.

**What the store protects.**

- **File permissions.** Files are written `0600` and directories created `0700`, through the same atomic
  temp-file-plus-rename path the subscription stores use. `dartclaw secrets audit` reports the credential directories,
  any file under `<data_dir>/credentials/`, or the config file itself when accessible beyond its owner. The dedicated
  Codex home is the exception: the `codex` CLI sets its modes, so there only `auth.json` is judged by its own mode and
  any other entry is reported only when no owner-only directory between it and the home keeps other users out.
- **No secret in argv.** The value is read from stdin only: a masked prompt or a pipe. No option carries it, so it
  never enters shell history or the process list.
- **Login-store collision refusal.** Opening the store refuses, before reading any credential, a path that
  symlink-resolves onto `$CODEX_HOME`/`~/.codex` or `$CLAUDE_CONFIG_DIR`/`~/.claude`. The named store never reads,
  writes, or probes those paths; provider auth-status probes and explicitly enabled Codex-home seeding are separate
  pre-existing paths that can read an operator login.
- **Path validation.** A name must match `^[a-z0-9][a-z0-9_-]{0,63}$`, checked before any path is constructed — the
  store is addressed by filename, so an unvalidated name would be an arbitrary-path write.
- **No echo over HTTP.** Stored credentials merge into the in-memory config, but the config API emits no `credentials`
  key, so neither `GET /api/config` nor a `PATCH` read-before-merge returns one.

**What the store does not do.** It is a store, not a vault. Read the following as a list of properties it deliberately
lacks, not as an oversight:

- **No encryption at rest.** The file holds the secret in plaintext. Anyone who can read the file, or a backup or
  snapshot of it, has the secret. Its confidentiality is exactly the confidentiality of `<data_dir>`.
- **No OS keychain integration.** Nothing here touches the macOS Keychain, the Secret Service API, or any credential
  helper. That is a pinned invariant, not a gap awaiting an implementation.
- **No rotation, expiry, or read auditing** for named entries. An API key carries no expiry to track, and the store
  keeps no access log.

For a deployment where those properties matter, keep delivering the secret from an external secret manager through a
`${VAR}` reference — which keeps working unchanged — and use `dartclaw secrets audit` to confirm nothing drifted back
into the config file.

**Reach of a credential named by a `type: shell` scheduled job.** A shell job's `env` map names `credentials.<name>`
entries; the resolved value reaches only that command's child process, and neither `dartclaw.yaml` nor the job's logged
result carries it. Only an `api_key` entry with a non-empty value is presented — an absent entry, a `github-token`, or
an empty value skips the whole job with the reason in the log. The command itself is operator-declared configuration
with the same trust as `credentials.*`: no guard evaluates it, which is why the kind is file-only and unreachable from
chat and from every HTTP and tool write surface. A successful output file is owner-only on POSIX; on Windows it
inherits the data directory's ACLs. See [Scheduling § Shell jobs](scheduling.md#shell-jobs).

### Security Properties

- **Key isolation** – provider credentials never exist inside the container: not in environment variables, mounted or
  generated files, command arguments, or generated client configuration
- **No shared token** – containers receive no shared operator MCP bearer; the execution-scoped pipe is the identity
- **Pinned destination** – the adapter owns the upstream origin and the allowed request paths, so a container cannot
  name where its traffic goes
- **Sole egress** – `network:none` means host-owned pipes are the only way out of the container. `workspace` has a
  read-only `registry` surface for public packages, pinned to the exact origins of the enabled
  `container.registries` records on their respective routes, with GET/HEAD only and no credentials.
  `restricted` never receives it. The provider pipe refuses any
  request declaring a provider-side network tool (web search/fetch, remote MCP connectors), which would otherwise run at
  the provider where `network:none` cannot reach it. The container's web path is instead the bridged canonical
  `web_search` / `web_fetch` grant: those run host-side, under the SSRF and private-range policy, NetworkGuard's domain
  allowlist (the built-in defaults plus `guards.network.extra_allowed_domains` and
  `agent_overrides.<id>.extra_domains`), and content classification. This applies to every container profile, not just
  `restricted`
- **Non-replayable** – authority is bound to one execution and revoked on release; a captured pipe cannot be revived

## ACP and Logical-Agent Security Modes

ACP registrations are admitted only when they match a verified target profile. The shipped wiring produces no
guard-mediated ACP classification: `requires_guard_mediation: true` is refused at startup because terminal reverse-calls
are not advertised and no live target probe is wired. Admitted ACP registrations are host-only.

| Mode | When to use | Security claim |
|------|-------------|----------------|
| Direct provider, verified | The registration matches a verified target profile and does not require guard mediation | Host-only. Filesystem reverse-calls are evaluated by DartClaw guards, but the shipped wiring makes no end-to-end guard-mediation claim |
| Relay provider | The ACP target forwards work through another provider CLI or relay path | No guard-mediation claim, so a container is the only boundary it could have — and DartClaw has no ACP container mediation, so the registration is rejected at startup |
| Unverified | The registration has no matching verified target profile | Rejected at startup; the shipped wiring has no path that promotes it to guard-mediated |
| Codex agent sessions | Codex with `approval: on-request` | Guard-mediated for supported command, file-change, and MCP operations that emit provider approval requests; unevaluated authority is declined and the sandbox remains an independent boundary |

Logical agents select providers through `agent.agents.<id>.provider` and may select `security_profile: workspace|restricted` independently. The built-in search agent requests `restricted`; other agents use an enforced ACP provider profile when present, otherwise `workspace`. Provider startup validation and exact provider/profile worker acquisition enforce the configured boundary before a logical-agent session can run. An unavailable `restricted` profile fails closed instead of falling back to host execution. An ACP provider runs on the host only, so give an agent that uses one an explicit `execution: host`; a resolved container policy is refused before the turn starts.

DartClaw does not advertise ACP `terminal/create` on any host; filesystem reverse-calls remain available. Host terminal execution stays disabled until DartClaw can prove containment of the complete spawned process tree.

## Audit Logging

Every guard warning and block is written to `audit-YYYY-MM-DD.ndjson` in the data directory with its timestamp, verdict, reason, and context, and logged. A refused `shell` call's entry also carries the command, with secrets masked by the same redaction as log output (built-in patterns plus `logging.redact_patterns`) and cut to 2048 characters, so you can see what was blocked without opening the provider transcript. The health dashboard's audit table, behind gateway auth, does not show the command. Post-tool-use events log success/failure to the process log.

Retention controls are explicit and disabled or conservative by default:

| Data | Config key | Purpose |
|------|------------|---------|
| Guard audit partitions | `guard_audit.max_retention_days` | Deletes dated guard audit files older than the limit |
| Sessions | `sessions.maintenance.prune_after_days` | Archives or prunes inactive sessions when maintenance is enabled |
| Cron sessions | `sessions.maintenance.cron_retention_hours` | Deletes orphaned cron sessions older than the limit |
| Task artifacts | `tasks.artifact_retention_days` | Cleans terminal task artifacts after terminal tasks complete |
| Knowledge inbox processed files | `knowledge.inbox.processed_retention_days` | Removes processed inbox files after the configured retention window |

Set these values deliberately for production deployments. Retention reduces local data exposure, but it is not a substitute for provider-side data retention controls in Anthropic, OpenAI, Mistral, or another configured provider account.
