# Windows

DartClaw targets the core runtime on native Windows x64: the server, Web UI, worker execution, sessions, and
PostgreSQL-backed storage/search. Unix-coupled security and sidecar
features do not have full Windows parity; the matrix is the support contract.

## Install and Upgrade

Run the checksum-verifying PowerShell installer:

```powershell
irm https://raw.githubusercontent.com/DartClaw/dartclaw/main/install.ps1 | iex
```

It downloads `dartclaw-v<version>-windows-x64.zip` and installs its `VERSION`, `bin/dartclaw.exe`, and any selected
native embedding libraries under `%LOCALAPPDATA%\Programs\DartClaw` by default. It persists
`%LOCALAPPDATA%\Programs\DartClaw\bin` on your user `PATH`. Open a new terminal before checking the installation:

```powershell
dartclaw --version
```

Re-run the installer to upgrade. It stages and verifies the complete replacement before activating it. To use a
different root, download `install.ps1` and pass `-InstallRoot`.

The public Scoop bucket contains the versioned Windows manifest. Install or upgrade with:

```powershell
scoop bucket add dartclaw https://github.com/DartClaw/scoop-dartclaw
scoop install dartclaw/dartclaw
scoop update dartclaw
```

The same bucket carries `dartclaw-workflow`, the standalone workflow host with no server, channel ingress or Web UI.
It is co-installable with `dartclaw`:

```powershell
scoop install dartclaw/dartclaw-workflow
dartclaw-workflow --version
```

## Provider Setup

Install Claude Code or Codex separately and confirm the binary runs before starting DartClaw:

```powershell
claude --version
codex --version
```

Then store a subscription credential in DartClaw's own credential store, which is what the default authentication mode
presents:

```powershell
claude setup-token
dartclaw auth claude

dartclaw auth codex
```

Under DartClaw-managed auth the vendor CLIs stay signed out, and `claude auth status` reporting not-logged-in is
expected. Signing in only with the vendor's own flow (`claude auth login`, a bare `codex login`) leaves DartClaw without
a credential of its own: for Claude that still works and reports as *Lifetime not checkable*, but for Codex it is
reported as requiring re-authentication and raises a critical alert. Exporting `ANTHROPIC_API_KEY` / `CODEX_API_KEY`
instead keeps the API-key path.

Windows applies no owner-only permissions to the credential store – it inherits the data directory's ACLs, so restrict
that directory to your account. See
[Security § Setting Up Subscription Authentication](security.md#setting-up-subscription-authentication).

### Codex project trust

Codex may emit this provider-setup warning for an untrusted project:

> Project-local config, hooks, and exec policies are disabled until the project is trusted.

This means files under the project's `.codex` directory are intentionally ignored. If you require those local
settings, add the exact project path to `~/.codex/config.toml` and restart the worker or DartClaw:

```toml
[projects."C:\\path\\to\\your\\project"]
trust_level = "trusted"
```

Trust only projects whose local Codex configuration you have reviewed.

## Capability Matrix

Run `dartclaw doctor` for the Windows-specific `windows.reload_mode` and `windows.git_bash` checks plus PostgreSQL
connection, role, version, schema and optional-vector readiness.

| Capability | State | Windows behavior | Remediation |
|---|---|---|---|
| Core server, Web UI, and sessions | supported | Each tagged Windows archive passes the deterministic runtime smoke on native Windows x64 before publication | Keep the release artifact's `bin/` and `lib/` directories together |
| Claude and Codex harness turns | supported | Both live provider transports passed the 0.21 native-Windows compatibility check; repeat after relevant provider integration or protocol changes | Install and authenticate the provider CLIs |
| PostgreSQL storage and lexical search | supported | Uses a separately installed native or managed PostgreSQL 14+ service; no container engine or pgvector is needed for lexical mode | Follow [PostgreSQL](postgresql.md#windows-x64), provision a restricted runtime role, then run `dartclaw doctor --fix` and `dartclaw init` again before starting the server |
| Config reload | supported | Use file watching with `gateway.reload.mode: auto`; SIGUSR1 is POSIX-only | Enable `auto` and save the config file atomically |
| Bash workflow steps | degraded | Run through Git Bash when `bash.exe` is found; otherwise the step fails with `bash steps require Git Bash on Windows`. Timeout cleanup does not claim descendant-process containment; unconfirmed cleanup blocks later Bash steps until restart | Install Git for Windows; use POSIX for commands requiring process-tree containment |
| Container isolation | unavailable | Native Windows fails closed because the per-authority bridge pipes and owner-only permissions require POSIX facilities | Run DartClaw on a POSIX host or in WSL |
| Channel sidecars | unverified | Native Windows operation of GOWA and signal-cli sidecar paths is not qualified | Run channel sidecars on a supported POSIX deployment or validate them independently |
| Provider sandbox parity | unverified | Claude's native sandbox is unavailable; restrictive Codex sandbox modes were not qualified for the Windows release | Use a POSIX host or WSL when a qualified isolation boundary is required |

For Windows config reload, use:

```yaml
gateway:
  reload:
    mode: auto
```

`gateway.reload.mode: signal` is not a Windows reload path. A signal-trigger attempt reports that SIGUSR1 is
POSIX-only and points back to file-watch `auto` mode.

## Runtime Smoke Validation

The release-readiness profile checks server startup, Web UI load, PostgreSQL lexical search, and file-watch
config reload. Claude and Codex turns are optional compatibility layers.

From a native Windows x64 checkout, run it against a release artifact:

```powershell
./dev/testing/profiles/windows-runtime/run.ps1 `
  -ArtifactPath ./build/dartclaw-v<version>-windows-x64.zip `
  -SkipProviders
```

Read `.agent_temp/windows-runtime-smoke.md`. Artifact mode is release-ready only when every required core layer passes.
Omit `-SkipProviders` to exercise authenticated Claude and Codex turns as well; an attempted provider failure fails that
run. The report is local test output, not release metadata.

Source-mode smoke is useful for diagnosis, but it does not replace native x64 artifact, PostgreSQL service, installer, or
process-lifecycle qualification.
