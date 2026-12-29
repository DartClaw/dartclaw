# DartClaw User Guide

An experimental, security-conscious AI agent runtime built with Dart. This guide covers installation, configuration, daily use, and extending DartClaw for your workflow.

## Start Here

| If you want to... | Read this |
|---|---|
| Get DartClaw running for the first time | [Getting Started](getting-started.md) |
| Set up a personal assistant with scheduled briefings, journaling, and research | [Personal Assistant Guide](recipes/00-personal-assistant.md) |
| Understand how DartClaw works | [Architecture](architecture.md) |

## Core Guides

| Guide | What it covers |
|-------|---------------|
| [Getting Started](getting-started.md) | Standalone binary install, source-based dev path, first session |
| [Windows](windows.md) | Native Windows x64 install, provider setup, smoke validation, and capability limits |
| [Configuration](configuration.md) | `dartclaw.yaml` reference, environment variables, CLI flags |
| [CLI Operations](cli-operations.md) | Connected vs standalone CLI mode, authentication, server detection, headless operations |
| [CLI Reference](cli-reference.md) | Commands, flags, and exit codes |
| [Workspace](workspace.md) | Owner and named-agent workspace bindings, behavior files, memory ownership, prompt assembly, git sync |
| [Security](security.md) | Guard chain, container isolation, host-mediated credentials, read-only package-registry egress, and language toolchain images |

## Features

| Guide | What it covers |
|-------|---------------|
| [Agents](agents.md) | Providers (Claude, Codex, ACP), logical-agent sessions, worker capacity, choosing the right model |
| [Scheduling](scheduling.md) | Heartbeat, cron jobs, delivery modes, and per-fire run records for prompt jobs |
| [Search & Memory](search.md) | Search agent, principal-scoped memory and conversation search, reader domains for shared records, hybrid search, evidence |
| [Tasks](tasks.md) | Task lifecycle, worktrees, execution-surface review holds, the review feedback record, and run metrics |
| [Governance](governance.md) | Admin senders, rate limits, daily token budgets, loop detection, and the `/stop` / `/pause` / `/resume` emergency controls |
| [Workflows](workflows.md) | Custom workflows, the built-in one and the starting points to copy, progressive refinement, trigger surfaces, promotion and publish approval holds, and the improvement workflow and its proposals |
| [Workflow Reference](workflows-reference.md) | Workflow YAML fields and definition discovery metadata |
| [AndThen Skills](andthen-skills.md) | Canonical `andthen:<name>` workflow references, provider aliases, and installing and updating the `dartclaw` plugin |
| [Projects & Git](projects-and-git.md) | Project directory, git worktrees, branch management, merge strategies |
| [Web UI & API](web-ui-and-api.md) | Work navigation, the runs list and its Metrics tab, the improvement inbox, conversation inbox, commands, temporary chats, effective context, REST API, SSE streaming |
| [Context Engine Mode](context-engine.md) | Read-only `/mcp` access, reader domains and attributed evidence |

## Channels

| Guide | What it covers |
|-------|---------------|
| [WhatsApp](whatsapp.md) | GOWA sidecar setup, QR pairing, DM/group access control |
| [Signal](signal.md) | signal-cli setup, registration, sealed-sender, voice verification |
| [Google Chat](google-chat.md) | GCP service account, JWT verification, Cards v2, slash commands |
| [Slack](slack.md) | App manifests, Socket Mode or signed Events API, credentials, doctor checks, threads and slash commands |

## Recipes

Ready-to-use workflow recipes with copy-pasteable configs:

| Guide | Description |
|-------|-------------|
| [**Personal Assistant**](recipes/00-personal-assistant.md) | Turnkey setup: briefings + journaling + research + reflection |
| [Morning Briefing](recipes/01-morning-briefing.md) | Daily news/weather delivery |
| [Daily Memory Journal](recipes/02-daily-memory-journal.md) | End-of-day observation capture |
| [Scheduled Task Queue](recipes/03-scheduled-task-queue.md) | Multi-job automation pipeline |
| [Knowledge Inbox](recipes/04-knowledge-inbox.md) | Inbox ingestion, reader domains and attributed evidence drops |
| [Contact/CRM Tracker](recipes/05-contact-crm-tracker.md) | WhatsApp/Signal contact management |
| [Research Assistant](recipes/06-research-assistant.md) | Interactive research with persistent memory |
| [Nightly Reflection](recipes/07-nightly-reflection.md) | Self-improvement via error/learning analysis |

See also: [Common Patterns](recipes/_common-patterns.md) | [Troubleshooting](recipes/_troubleshooting.md)

## Extending

| Guide | What it covers |
|-------|---------------|
| [Customization](customization.md) | L1-L5 customization ladder: behavior files to source code |
| [Deployment](deployment.md) | LaunchDaemon, systemd, egress firewall |
| [PostgreSQL](postgresql.md) | Native setup, least-privilege provisioning, backups, restore, and schema upgrades |
| [Deprecated Configuration Keys](deprecated-config-keys.md) | Exact 0.27-only parser tolerances and replacements |

## SDK Guide

Building custom agents with DartClaw as a library? Start with the [SDK Quick Start](../sdk/quick-start.md), then use [Concepts](../sdk/concepts.md), [Architecture](../sdk/architecture.md), [Security](../sdk/security.md), the [Package Guide](../sdk/packages.md), and the [runnable examples](../../examples/sdk/).
