# Contributing to DartClaw

## Planning and branches

Start with the [product](dev/PRODUCT.md). On a milestone branch, keep the active requirements, plan,
stories, designs and research together in `dev/specs/<version>/`. The [spec lifecycle](dev/guidelines/SPEC-LIFECYCLE.md)
covers planning through release. [The project document index](AGENTS.md#project-document-index) lists the
other design, architecture and testing references.

Keep changes on the assigned branch. Milestone work lands on `feat/<version>`. Squash-merge to `main`
once per release, following [release preparation](dev/guidelines/RELEASE_PREPARATION.md).

## Development setup and checks

```bash
dart pub get
dart run dev/tools/embed_assets.dart                                   # generates the embedded asset libraries lib/ imports
dart pub get --directory dev/tools/mascot_favicon --enforce-lockfile   # standalone tool that dart analyze also covers
dart analyze
dart format --line-length=120 --output=none --set-exit-if-changed .
bash dev/tools/test_workspace.sh                                      # the full test tier
```

GitHub `Checks` runs `Check` (dependencies, assets, format, analyze, architecture) and `PowerShell scripts` only.
Tests, fitness and PostgreSQL run locally; the release check's `linux` gate runs local gates and container posture
in a Lima Ubuntu VM on the same commit. A test regression fails the local `tests` gate while GitHub stays green.
The final squash SHA needs both GitHub jobs green; local evidence carries through the release ledger's input
comparison because the squash commit has the branch tip's Git tree.

PostgreSQL contract tests run against a disposable PostgreSQL 14+ service. [Key Development Commands](dev/guidelines/KEY_DEVELOPMENT_COMMANDS.md) lists the faster tiers, single-test runs, and the CI-equivalent gate. Contributor docs live under [`dev/`](dev/).
