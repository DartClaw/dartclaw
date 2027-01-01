<h1 align="center">
  <a href="assets/logo-banner-1280-8bit.png"><img src="assets/logo-banner-1280-8bit.png" alt="DartClaw" width="720"></a>
</h1>

<p align="center">
  <strong>Agentic powers. No supply-chain roulette. Secure by design.</strong>
</p>

<p align="center">
  <a href="https://github.com/DartClaw/dartclaw/releases"><img alt="Latest release" src="https://img.shields.io/github/v/release/DartClaw/dartclaw?include_prereleases&label=release&color=40a02b"></a>
  <a href="#quick-start"><img alt="Platforms" src="https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20Windows-1e66f5"></a>
  <a href="#secure-by-design-not-by-prompt"><img alt="Zero npm" src="https://img.shields.io/badge/npm-zero-40a02b"></a>
  <a href="docs/guide/getting-started.md"><img alt="Agents" src="https://img.shields.io/badge/agents-Claude%20Code%20%7C%20Codex%20%7C%20ACP-e07c4f"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-8839ef"></a>
</p>

<p align="center">
  <a href="#quick-start"><b>Quick start</b></a> ·
  <a href="#what-you-get">What you get</a> ·
  <a href="#from-spec-to-pull-request">Spec to PR</a> ·
  <a href="#secure-by-design-not-by-prompt">Security</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#documentation">Docs</a> ·
  <a href="docs/guide/recipes/README.md">Recipes</a>
</p>

**DartClaw turns the coding agents you already use into a persistent, security-conscious personal AI: equal parts assistant, context engine, and software factory.**

It is self-hosted and runs on the Claude or Codex subscription you already have, or on an API key. It remembers across sessions, works on a schedule and in the background, answers from WhatsApp, Signal, Slack, and Google Chat, and takes a spec to a reviewed pull request. All of it ships as one AOT-compiled Dart binary with its own web UI, REST API, and CLI, and with no Node.js and no npm. The boundaries are enforced by the host, not by the prompt: a fail-closed guard chain, opt-in container isolation, and provider credentials that never enter the container.

<p align="center">
  <a href="assets/screenshots/hero.jpg"><img src="assets/screenshots/hero.jpg" alt="DartClaw's web UI: a workflow run paused at its approval gate, beside an assistant answer built from 11 tool calls, knowledge-graph facts with citations, and the scheduled jobs" width="100%"></a>
</p>

> [!NOTE]
> DartClaw is **experimental** and pre-1.0. Breaking changes land between releases while the core matures; each one is
> listed in the [CHANGELOG](CHANGELOG.md).

## What you get

| What | In practice |
|---|---|
| [**An assistant on your phone**](docs/guide/web-ui-and-api.md) | Chat in the web UI or over WhatsApp, Signal, Slack, and Google Chat. A team channel gets one shared agent session per thread, and workflow approvals arrive there with Approve and Reject buttons for your admins. |
| [**Memory that lasts**](docs/guide/context-engine.md) | The Context Engine keeps an agent-curated wiki, a knowledge graph with history, and long-term memory. Agents get compact answers with citations. You browse the same knowledge as it is now or as it was at any earlier point, and other tools such as your IDE read it with their own read-only token. |
| [**Work that happens without you**](docs/guide/scheduling.md) | Scheduled jobs deliver a morning briefing at 7, scan a knowledge inbox at noon, and reflect on the day overnight. The [recipes](docs/guide/recipes/README.md) are complete setups to copy. |
| [**A software factory**](docs/guide/workflows.md) | The built-in workflow takes a plan and its specs to a reviewed pull request, with per-step token accounting. Your own definitions can add approval gates. [More below](#from-spec-to-pull-request). |
| [**Background tasks with a review queue**](docs/guide/tasks.md) | Hand off work, keep chatting, and accept or reject the result later. A task can run in its own git worktree and on a different provider, so Claude and Codex work side by side. |
| [**Several agents, one runtime**](docs/guide/agents.md) | Claude Code and Codex are first-class. Goose and Vibe run over the Agent Client Protocol (ACP), unguarded on the host once you accept that in the config. Named agents carry their own model, persona, and private memory, and hand work to each other. |
| [**Operable from anywhere**](docs/guide/cli-reference.md) | A full web UI with live streaming, a REST API, and a CLI for everything from `serve` to tasks, workflows, and jobs. |

<table>
  <tr>
    <td width="50%"><a href="assets/screenshots/chat.jpg"><img src="assets/screenshots/chat.jpg" alt="A project chat: the agent reads the repository with 11 tool calls and explains its structure"></a></td>
    <td width="50%"><a href="assets/screenshots/task-review.jpg"><img src="assets/screenshots/task-review.jpg" alt="Task review: a background task waiting on you after one push-back, with its token use, its timeline, and Accept, Reject and Push Back"></a></td>
  </tr>
  <tr>
    <td align="center"><em>Chat with an agent that reads your repository</em></td>
    <td align="center"><em>Accept, reject or push back a background task</em></td>
  </tr>
  <tr>
    <td width="50%"><a href="assets/screenshots/knowledge.jpg"><img src="assets/screenshots/knowledge.jpg" alt="Knowledge Hub: knowledge-graph facts the agent recorded, each with its source citation"></a></td>
    <td width="50%"><a href="assets/screenshots/scheduling.jpg"><img src="assets/screenshots/scheduling.jpg" alt="Scheduling: morning briefing, knowledge inbox and nightly reflection jobs"></a></td>
  </tr>
  <tr>
    <td align="center"><em>Knowledge Hub: facts with citations</em></td>
    <td align="center"><em>Scheduled jobs</em></td>
  </tr>
</table>

<p align="center"><sub>Click any image to open it at full size.</sub></p>

## Quick start

Three commands take you from nothing to a running assistant. This is the Homebrew path for macOS and Linux; Windows and source builds are folded below.

**Before you start**, have an agent CLI installed and signed in: [Claude Code](https://code.claude.com/docs) (`claude`) or [Codex CLI](https://github.com/openai/codex) (`codex`).

**1. Install**

```bash
brew install DartClaw/dartclaw/dartclaw
```

This also installs PostgreSQL 18. Keep the full name `DartClaw/dartclaw/dartclaw`: Homebrew refuses formulae from a third-party tap you have not trusted, and installing by full name trusts this one. A plain `brew tap` followed by `brew install dartclaw` fails. To use a PostgreSQL server you already have, add `--without-postgresql@18` ([PostgreSQL guide](docs/guide/postgresql.md)).

**2. Set up**

```bash
dartclaw init
```

`init` asks a few questions, then "Create the PostgreSQL database now?". If PostgreSQL is not running, it offers to start it. Say yes and it creates its own database and a restricted login, stores the connection, and writes the config. There is no SQL to run and no connection string to write. Where your login is not a PostgreSQL administrator (Debian, Ubuntu, a managed service), `init` asks for an administrator URL instead, uses it once, and does not store it ([details](docs/guide/postgresql.md#provision-the-database)).

**3. Start**

```bash
dartclaw serve
```

Open the link `serve` prints. It carries your sign-in token and leads to `http://localhost:3333`. Click **New Chat** and say hello.

> [!TIP]
> If something does not start, `dartclaw doctor` lists what is missing and how to fix it.

**Next steps**

- **Isolate the agents.** Out of the box they run on your machine with guards but no container. To put them in one, install Docker or Podman, set `container.enabled: true`, and store a provider credential with `claude setup-token` followed by `dartclaw auth claude`, because a container cannot use your CLI login ([Security guide](docs/guide/security.md#container-isolation)).
- **Use Codex or an API key.** `init` asks which provider to use and whether it signs in with your subscription or reads an API key from `ANTHROPIC_API_KEY` or `CODEX_API_KEY`.
- **Run the built-in coding workflow.** Install the [AndThen](docs/guide/andthen-skills.md) and [DartClaw](docs/guide/andthen-skills.md#the-dartclaw-plugin) plugins for the provider you use.
- **Connect a chat channel, run as a service, or use a managed database.** [Getting Started](docs/guide/getting-started.md) covers each. If you chose another instance directory in `init`, pass `--config <path>` to the commands above.

<details>
<summary><strong>Windows, workflow-only hosts, and source builds</strong></summary>

**Windows x64** via [Scoop](https://scoop.sh):

```powershell
scoop bucket add dartclaw https://github.com/DartClaw/scoop-dartclaw
scoop install dartclaw/dartclaw
```

Or via the checksum-verifying PowerShell installer, which installs under `%LOCALAPPDATA%\Programs\DartClaw` and adds its
`bin` directory to your user `PATH` (re-run it to upgrade):

```powershell
irm https://raw.githubusercontent.com/DartClaw/dartclaw/main/install.ps1 | iex
```

Container isolation is unavailable on native Windows; the [Windows guide](docs/guide/windows.md) lists what works there.

**Workflow-only hosts and CI** use the standalone workflow binary, which needs no server and no database:

```bash
brew install DartClaw/dartclaw/dartclaw-workflow
dartclaw-workflow init
dartclaw-workflow run implement-plan --json --var FEATURE=dev/specs/checkout
```

`dev/specs/checkout` is a plan directory that `andthen:plan` wrote. The built-in `implement-plan` calls skills from the
[AndThen](docs/guide/andthen-skills.md) and [DartClaw](docs/guide/andthen-skills.md#the-dartclaw-plugin) plugins, so
install both for the provider you run.

**From source** (requires the Dart SDK 3.13 or later):

```bash
git clone https://github.com/DartClaw/dartclaw.git && cd dartclaw
dart pub get
bash dev/tools/build.sh
./build/bin/dartclaw --version
```

The build produces `build/bin/dartclaw` and `build/bin/dartclaw-workflow`.

</details>

## From spec to pull request

<p align="center">
  <a href="assets/diagrams/readme-spec-to-pr.svg"><img src="assets/diagrams/readme-spec-to-pr.svg" alt="The implement-plan workflow in six stages: discover the plan, implement each open story in its own git worktree with the fast check, review the code and the architecture side by side, remediate and re-review for up to three passes, run the full check, and ship as a pull request" width="100%"></a>
</p>

The built-in `implement-plan` workflow takes an existing AndThen plan, or one story's spec, to a reviewed pull request. `code-review`, which reviews a branch or pull request and fixes what it finds, is a [starting point](docs/guide/workflows.md#starting-points): a file you copy into your project and own. Each agent step is a task with its own session and token count. An approval gate in your own definition stops the run until you decide, in the web UI or from Slack or Google Chat.

- **Start a run from anywhere**: chat, a web form, a GitHub PR webhook, or CI.
- **Write your own** in YAML, with loops, parallel steps, gates, and typed outputs ([YAML reference](docs/guide/workflows-reference.md)).
- **Run it without a server.** The standalone `dartclaw-workflow` binary needs no server and no database, which suits CI.
- `implement-plan` and `code-review` use skills from the [AndThen](docs/guide/andthen-skills.md) plugin; `implement-plan` also needs the [DartClaw](docs/guide/andthen-skills.md#the-dartclaw-plugin) plugin.

<table>
  <tr>
    <td width="50%"><a href="assets/screenshots/workflows.jpg"><img src="assets/screenshots/workflows.jpg" alt="Workflows: a run awaiting approval above two completed runs, and cards for three available workflows with their steps and variables"></a></td>
    <td width="50%"><a href="assets/screenshots/workflow-run.jpg"><img src="assets/screenshots/workflow-run.jpg" alt="A workflow run paused at its approval gate, with Approve, Reject and Request changes, token count, and the step list"></a></td>
  </tr>
  <tr>
    <td align="center"><em>Runs and available workflows</em></td>
    <td align="center"><em>A run waiting at its approval gate</em></td>
  </tr>
</table>

## Secure by design, not by prompt

Agent frameworks usually ask the model to behave. DartClaw puts the boundaries in the operating system and the host.

<p align="center">
  <a href="assets/diagrams/readme-trust-boundary.svg"><img src="assets/diagrams/readme-trust-boundary.svg" alt="Trust boundary in container mode: requests pass the host's guard chain, the agent runs in a container with no network and no credential, and model calls, MCP tools and packages leave only through the host's gateway, which adds the credential" width="100%"></a>
</p>

- **Containers when you ask for them.** With `container.enabled: true` and Docker or Podman installed, agent turns run in a container with `--network none`, `--cap-drop ALL`, a read-only root filesystem, a non-root user, and a mount allowlist. If the host cannot isolate, the server refuses to start rather than run unisolated. Without that key the agents run on the host with guards but no OS boundary (advisory mode), and the server says so at startup.
- **No credentials in the container.** The Host Gateway serves separate `provider`, `mcp` and `registry` bridge surfaces over host-opened pipes. The host adds credentials to model calls and grants MCP by tool allowlist. Only `workspace` can read public package registries over the mirror. No socket is mounted and no port is published.
- **A fail-closed guard chain.** Command, file, network, and content guards check the agent's tool calls and block when in doubt. The content guard has a model classify what is handed to an agent and what it fetches from the web. Every block lands in the audit log.
- **Runtime governance you switch on.** Per-sender rate limits, daily token budgets, loop detection, and `/stop`, `/pause`, `/resume` commands that the host, not the model, handles on every channel.
- **Nothing fetched at runtime.** One compiled binary carries its web UI, templates, and built-in workflow. A bare install starts with no asset downloads and no first-run network request, and local fitness checks hold dependencies and package boundaries.

> [!IMPORTANT]
> Container isolation is opt-in. Until you set `container.enabled: true`, Claude Code and Codex run as host processes in
> advisory mode: the guards apply, but there is no OS boundary. The server says so at startup.

Each provider keeps its own documented security posture. ACP agents, for example, run on the host without a container or guards. The [Security guide](docs/guide/security.md) states what each mode does and does not protect.

## How it works

<p align="center">
  <a href="assets/diagrams/readme-overview.svg"><img src="assets/diagrams/readme-overview.svg" alt="Overview: work arrives over the web UI, REST API, CLI, chat channels, schedules and triggers; one Dart binary provides the assistant, the context engine and the software factory, enforces the boundaries and keeps the state; it drives Claude Code, Codex and ACP agents over stdio" width="100%"></a>
</p>

Two layers with a hard trust boundary between them:

- **The Dart host** owns state, the HTTP API, the web UI, security policy, scheduling, channels, task orchestration, and governance.
- **The agent runtime** reasons and runs tools, either inside a container or as a host process.

One orchestration contract covers every provider, while each keeps its own protocol and capabilities. See [Architecture](docs/guide/architecture.md).

## Make it yours

The agent's personality, standing instructions, and memory are plain Markdown files you can edit and version, in the workspace at `~/.dartclaw/workspace/`: `SOUL.md`, `AGENTS.md`, `USER.md`, `TOOLS.md`, `MEMORY.md`, and `HEARTBEAT.md`.

Everything else is one typed `dartclaw.yaml`. A release-pinned JSON Schema gives your editor completion and validation, and nearly every setting can also be changed from the web UI's Settings page. A minimal file:

```yaml
port: 3333
database:
  url: ${DARTCLAW_DATABASE_URL}
agent:
  provider: claude
  model: sonnet
```

See the [Configuration guide](docs/guide/configuration.md) and [Customization](docs/guide/customization.md).

## Documentation

| Goal | Start here |
|---|---|
| Install and run it | [Getting Started](docs/guide/getting-started.md) · [PostgreSQL](docs/guide/postgresql.md) · [Windows](docs/guide/windows.md) · [Deployment](docs/guide/deployment.md) |
| Make it yours | [Configuration](docs/guide/configuration.md) · [Customization](docs/guide/customization.md) · [Workspace & memory](docs/guide/workspace.md) |
| Understand the security model | [Security](docs/guide/security.md) · [Governance](docs/guide/governance.md) · [Architecture](docs/guide/architecture.md) |
| Put agents to work | [Tasks](docs/guide/tasks.md) · [Workflows](docs/guide/workflows.md) ([YAML reference](docs/guide/workflows-reference.md)) · [Scheduling](docs/guide/scheduling.md) · [Agents](docs/guide/agents.md) · [Projects & Git](docs/guide/projects-and-git.md) |
| Give it knowledge | [Context Engine](docs/guide/context-engine.md) · [Search](docs/guide/search.md) |
| Connect a chat channel | [WhatsApp](docs/guide/whatsapp.md) · [Signal](docs/guide/signal.md) · [Slack](docs/guide/slack.md) · [Google Chat](docs/guide/google-chat.md) |
| Operate it | [Web UI & API](docs/guide/web-ui-and-api.md) · [CLI Operations](docs/guide/cli-operations.md) · [CLI Reference](docs/guide/cli-reference.md) |
| Copy a complete setup | [Recipes](docs/guide/recipes/README.md), starting with the [Personal Assistant](docs/guide/recipes/00-personal-assistant.md): briefings, journaling, research, and reflection |
| Build on the packages | SDK [Quick Start](docs/sdk/quick-start.md) · [Package Guide](docs/sdk/packages.md) · [Concepts](docs/sdk/concepts.md) · runnable [examples](examples/sdk/) |

The [full guide index](docs/guide/README.md) lists every page.

## Project structure

<details>
<summary>Apps and packages in the Dart workspace</summary>

```
apps/
  dartclaw_cli/          AOT-compilable CLI: serve, init, doctor, auth, workflow, tasks, sessions, jobs, projects, service, …
packages/
  dartclaw/              Client-tier umbrella: re-exports the client and kernel contracts
  dartclaw_client/       Dependency-free HTTP/SSE client for a running server
  dartclaw_kernel/       Shared models, config, guard contracts, and dependency-free utilities
  dartclaw_core/         Provider harnesses, channels, events, PostgreSQL repositories, lexical/hybrid search
  dartclaw_search/       Hybrid search composition, vector sync, and embedding providers
  dartclaw_runtime/      Composition root: HTTP API, web UI, SSE, tasks, scheduling, governance, containers, MCP
  dartclaw_workflow/     Workflow definitions, registry, parser/validator, and execution
  dartclaw_acp/          ACP harness adapter and target admission
  dartclaw_bridge/       Zero-dependency container bridge wire contract
  dartclaw_whatsapp/     WhatsApp channel (GOWA sidecar)
  dartclaw_signal/       Signal channel (signal-cli sidecar)
  dartclaw_slack/        Slack channel (Socket Mode or Events API)
  dartclaw_google_chat/  Google Chat channel (Workspace Events + Pub/Sub)
  dartclaw_testing/      Shared test fakes and utilities
docs/                    User guide and SDK guide
dev/                     Contributor docs, architecture, fitness checks, dev tools, testing profiles
```

</details>

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) has the setup, the checks to run before a pull request, and how CI and the local gates divide the work. Contributor docs live under [`dev/`](dev/).

## Inspirations & influences

Born from spending too much time wrangling AI agents and wondering why the tooling keeps making the same mistakes. These projects and people shaped how DartClaw thinks about the problem:

- **[OpenClaw](https://github.com/openclaw/openclaw)** and **[NanoClaw](https://github.com/nanocoai/nanoclaw)**: two earlier agent runtimes whose architectures, trade-offs, and battle scars directly informed DartClaw's design.
- **Cole Medin**: his work on building agentic systems, and especially his case for building your own agent runtime rather than depending on ever-shifting frameworks. DartClaw exists partly because of that argument.
- **Daniel Miessler**: creator of PAI and a relentless voice for treating AI security as real security, not vibes. The defense-in-depth model here owes a debt to that thinking.
- **[claude_agent_sdk](https://github.com/nshkrdotcom/claude_agent_sdk)**: early exploration of driving the Claude Code binary directly via JSONL, which validated the approach DartClaw's harness is built on.

## License

[MIT](LICENSE)
