# Release Preparation

**Shipping a version branch is releasing it.** `andthen:ship` on `feat/<version>` runs release preparation through
the scope-frozen commit (release sequence step 1) before it publishes, because that branch merges only as the release.
Consolidate the milestone PRD before pruning finished planning files. See [Spec Lifecycle](SPEC-LIFECYCLE.md)
for what to keep. Live or owner checks that the skill cannot run remain holds.

Start with the completed review evidence. Preparation normally consists of version pins and CHANGELOG, spec
consolidation and cleanup, focused checks for subsequent changes, squash to `main`, and one push-triggered Checks
run on that final commit. Do not repeat the full local or live suites merely because preparation or squashing
creates a new SHA. Do not push intermediate candidates just to obtain more GitHub CI runs.

Keep a qualification ledger under `.agent_temp/releases/<version>/` mapping every gate below to its command,
source SHA or saved reviewed diff, environment, result and log. Reuse a passing result only after comparing its
relevant inputs with the final candidate: source, tests, assets, lockfiles, tooling and configuration. Record the
comparison and both candidate identities. For subsequent changes, run the affected checks; run a full gate again
when its affected scope cannot be bounded. Version changes require version/schema checks and a build of the new
version. Documentation changes and spec consolidation alone leave runtime test evidence valid. Database and provider
evidence also requires the same relevant environment. Missing evidence remains a hold.

`bash dev/tools/release_check.sh --version <version> --local` runs all local gates when that coverage is missing.
It requires a clean committed candidate and records each gate under
`.agent_temp/releases/<version>/<gate>/<attempt>/`. No GitHub request is made. The runner's receipts and `--resume`
remain exact-commit checks: it does not import earlier review evidence or the ledger. Do not rerun everything
solely to make `--status` green when the ledger establishes coverage through recorded reuse.

```bash
# Run the local automated gates; stop at the first failure.
bash dev/tools/release_check.sh --version 0.27.0 --local
# Resume an unchanged candidate, reusing eligible passes.
bash dev/tools/release_check.sh --version 0.27.0 --local --resume
# Inspect recorded evidence without executing gates or contacting GitHub.
bash dev/tools/release_check.sh --version 0.27.0 --status
# Rerun one gate, including its dependency/asset preparation where needed.
bash dev/tools/release_check.sh --version 0.27.0 --gate tests
# Finish with fresh exact-commit GitHub evidence, without repeating local work.
bash dev/tools/release_check.sh --version 0.27.0 --gate ci
bash dev/tools/release_check.sh --version 0.27.0 --status
```

| Gate ID | Proof | Execution |
|---|---|---|
| `cleanup`, `versions` | No private roadmap or backlogs. After archiving, clear `dev/specs/` and temporary `dev/testing/evidence/`. The gate also rejects stranded files under `dev/{bundle,mockups,research,diagrams}/`. All version pins agree. | Host |
| `secrets` | No provider-shaped credential literal in tracked files (`dev/tools/secret_scan.sh`); fixtures assemble fake tokens at runtime | Host |
| `doc-cuts` | The release range removes at most 1000 net markdown lines (`dev/tools/check_doc_cuts.sh`), else a commit message in it carries `Docs-Cut: <reason>` | Host |
| `dependencies`, `assets` | Tracked enforced lockfiles; generated embedded assets | Host |
| `format`, `analyze`, `tests` | Formatting, static analysis, developer-tool checks and default app/package tests | Host |
| `postgres` | Plain PostgreSQL, explicit pgvector/hybrid, migration and restore contracts | Disposable live databases |
| `architecture`, `fitness` | Package rules, schemas and the Dart suite in `dev/fitness` | Host |
| `build` | Both host release bundles through `build.sh` | Host |
| `whitespace` | Whitespace errors in the candidate commit | Host |
| `linux` | Local gates, including `build`, then root container posture on the same commit | Lima Ubuntu arm64 VM; always refreshed |
| `ci` | `Check` and `PowerShell scripts` in the latest push-triggered Checks run | GitHub; always refreshed |

Release preparation owns coverage of these gates and reuses completed review proof where eligible. A story or spec
never carries a task that re-runs a release gate. Runner receipts are bound to a single committed candidate;
cross-commit reuse belongs in the qualification ledger with the input comparison. Story-level proof is the story's
own tests plus the `fast` / `full` tiers in [Key Development Commands](KEY_DEVELOPMENT_COMMANDS.md#testing-unit-integration-e2e).

For the first host build, populate the verified native archive cache using the command in
[Key Development Commands](KEY_DEVELOPMENT_COMMANDS.md#build). PostgreSQL contract tests may use container-provisioned
resources or explicit disposable endpoints; native operator setup does not require a container engine. The full
workspace gate excludes integration-tagged live tests.

Each `receipt.json` records the version, full commit SHA, Git tree, command arguments, host/SDK identity, a hash of
relevant environment settings, timestamps, exit status and the combined output log's Git object hash. Environment
values are not persisted. A `receipt.hash` sidecar protects the complete receipt against accidental edits or damage.
CI receipts also retain the run ID, URL and job results in the log. Attempts are retained;
a failed retry never falls back to an older pass. Preserve the final evidence directory with the release record.

Within the runner, `--resume` reuses only intact successful receipts for the same clean commit, commands and environment. Dependencies,
assets, cleanup, database, build, Linux and CI run again because their outputs or external state can change independently of
Git. A changed commit, dirty checkout, changed environment or missing/modified evidence makes a receipt `stale`.
An interrupted attempt remains `incomplete`. `--status` reports recorded results, not current external service health.
Do not edit the shared checkout while checks run; candidate identity is checked before and after execution.

Exit codes: **0** means the selected automated gates passed, **1** means failure, **2** means invalid arguments, and
**3** means missing/stale/incomplete coverage. `--quick` reports and skips the workspace `tests` gate and the composite
`linux` gate and exits 3 on an otherwise successful run. `--gate` and `--local` results cover only the selected
automated gates. Select only the manual, live, and platform checks relevant to changed surfaces and claims in this release.

Keep milestone-specific qualification instructions beside its plan and fold release-relevant results into the
milestone PRD. Qualification adds no release gates. Unavailable environments needed for a selected claim remain
holds. Defer optional device and owner audits under the experimental-stage testing scope below.

GitHub `Checks` runs only `Check` (dependencies, assets, format, analyze, architecture) and `PowerShell scripts`.
The final CI gate requires both green by name on the full HEAD SHA and excludes pull-request runs whose Check job
may intentionally skip. Tests, fitness, PostgreSQL and container posture run through local gates and the `linux`
gate. A test regression fails the local `tests` gate while GitHub stays green. Local results carry to the final
squash commit through the qualification ledger's input comparison: a squash commit has the branch tip's Git tree.
GitHub is consulted only by `ci`. Native Windows x64 qualification remains separate.

Use one final push-triggered Checks run. Inspect failures before retrying. For a confirmed infrastructure failure,
rerun only the failed jobs in that run. A check failure requires diagnosis and focused local verification; if source
changes, re-squash and push the corrected candidate, then obtain its exact-SHA checks. Do not repeat passed local
gates or live journeys whose inputs are unchanged. A failure is never waived as flaky without evidence.

## Checks on this machine and its VMs

Use the Mac for default suites, PostgreSQL, host builds, UI and live providers. Docker Desktop supplies local
container resources. The native Linux lane uses Lima, replacing the Parallels Ubuntu release lane; the
[Parallels guide](PARALLELS_LINUX_AGENT_VM.md) remains for desktop-agent use. Install Lima with `brew install lima`.
The `linux` gate creates `dartclaw-release-linux` from `dev/tools/lima/linux.yaml` once and reuses it. The template
provides Ubuntu arm64, its own Docker Engine and Dart (pinned with the Check job). The VM shares no host directories.
A Git bundle transfers the candidate `HEAD` and the host's `refs/heads/main`. The runner verifies the candidate's
commit and tree in a clean guest checkout and installs the bundled ref as local `main` for `doc-cuts`.
The guest keeps its own `.dart_tool`, build outputs and test data. Gate evidence comes from the checks inside the
running VM.

```bash
bash dev/tools/release_check.sh --version 0.27.0 --gate linux
```

`--local` includes `linux` after the host gates. The guest runs `--local --omit linux,ci` to prevent recursion and
GitHub API calls, then runs `sudo -E env "PATH=$PATH" bash dev/testing/profiles/container/run.sh --ci --built`.
Both boots exercise the executable and embedded bridge freshly built in that guest checkout. The guest
sets `DARTCLAW_NATIVE_ALLOW_DOWNLOAD=1` for the build's checksum-pinned native archive; pinned release-asset downloads
are allowed. The host receipt retains combined output and the candidate identity. Any failed guest gate stops the
lane before the profile; a failed profile fails the lane. A broken VM error names the VM and its recreation command.

The PowerShell parser and Error-severity analyzer have one entry point shared with CI:

```bash
./dev/tools/parallels_windows.sh powershell dev/tools/check_powershell.ps1
```

The Windows user needs Git and the script's pinned PSScriptAnalyzer version; the script fails if either is unavailable.
Pass `-InstallAnalyzer` to install that exact analyzer version for the current user, as CI does. Run commands against one
VM serially. Windows ARM64 can check scripts but does not prove native Windows x64 artifact compatibility. Retain the
four-target release matrix for native builds and the Windows x64 archive/installer tests. Local preparation need not
wait for that matrix on every iteration.

## Repository protection setup

The release cut requires `Check` and `PowerShell scripts` green on the pushed main commit. A required-check ruleset for `main`
is separate repository setup: enabling it would block the documented direct squash push until that exact commit has
passed checks on another ref. Set it up with a direct-push-compatible sequence outside the release cut. No PR is
required by this release workflow. Maintainers record milestone status in the private roadmap.

**Release-workflow dry run.** When a release lands a change to `dev/tools/build_*`, `dev/tools/install_windows_test.ps1`, `install.ps1`, `dev/testing/profiles/windows-runtime/`, or `.github/workflows/release-binaries.yml`, run `Release Binaries` from `workflow_dispatch` on the branch before squashing. It builds all four targets, validates the archives, runs the Windows smoke and the installer test, and publishes nothing — `publish` is gated on `github.ref_type == 'tag'`. Nothing else exercises that matrix until the tag is pushed.

## Pre-tag gates

- Run live provider or workflow tests for changed protocol and workflow paths, reusing qualifying review evidence.
  Select focused integration files or canaries for the affected journeys. A workflow definition change does not
  automatically require `workflow-live/run.sh --full`; use the full sweep only when changes affect the whole matrix
  or focused evidence cannot cover them. A failing
  scenario prompts a focused investigation, not a repeat of the whole live matrix.
- When Claude subscription authentication changes, run
  `dart test --run-skipped -t integration packages/dartclaw_runtime/test/integration/anthropic_setup_token_bearer_wire_check_test.dart`.
  Only `ACCEPTED` supports the subscription-default container claim; `SKIP` and `INCONCLUSIVE` are missing evidence.
- For changed UI behavior, start `bash dev/testing/profiles/plain/run.sh` and run the affected journeys from
  `dev/testing/UI-SMOKE-TEST.md` in one desktop browser. Add a narrow viewport for layout changes. Apply the
  [experimental-stage testing scope](TESTING-STRATEGY.md#verification-scope-at-the-experimental-stage).
- Windows x64 release smoke: the tag workflow builds the archive from the tagged source, validates its layout, runs the deterministic Windows smoke against a native PostgreSQL 14+ service with provider turns disabled, and tests the installer against the staged archive. Live Claude and Codex turns are compatibility checks to repeat after relevant provider integration or protocol changes, not per-release publication inputs. When a provider interception path changes, its compatibility check must exercise at least one denied and one allowed operation for every claimed guard-mediated category; a conversational success alone is insufficient.
- Distribution publication security: before widening or rotating `HOMEBREW_TAP_TOKEN`, confirm the `distribution-publication` environment requires approval and permits only `v*` tags, and confirm a repository ruleset restricts creation/deletion of `v*` tags. Store the secret on that environment, not at repository scope. The fine-grained PAT must select only `DartClaw/homebrew-dartclaw` and `DartClaw/scoop-dartclaw` with `contents:write`. Do not authorize the Scoop repository while either protection is absent. The existing token scope is an operator-maintained invariant: routine releases do not ask to reconfirm it, and it is audited only after token rotation or widening, or a change to the environment or repository protections.
- When installation guidance changes, confirm provider CLIs remain explicit operator prerequisites rather than Homebrew dependencies.
- For changed container behavior, run the affected container integration file on **Linux Docker** and
  **Docker Desktop / OrbStack**; record engine, host OS, date, pass counts and any skips. A container-execution claim
  needs both engines. The default-suite matrix (`packages/dartclaw_runtime/test/execution_conformance_matrix_test.dart`)
  detects missing provider/execution/surface evidence; run the relevant fixtures it names.

For each selected manual/live/platform check, record the candidate SHA, command, environment, result, time and
artifact paths. Evidence from an earlier commit can be reused only when the relevant paths have the same Git tree
in the final candidate; record both SHAs and the path comparison. Optional accessibility/device audits follow the
experimental-stage scope in
[Testing Strategy](TESTING-STRATEGY.md#verification-scope-at-the-experimental-stage); deferred audits are not passes.

## Post-tag audits

- Release assets: confirm GitHub Releases has `dartclaw-v{VERSION}-macos-arm64.tar.gz`, `dartclaw-v{VERSION}-linux-x64.tar.gz`, `dartclaw-v{VERSION}-linux-arm64.tar.gz`, and `dartclaw-v{VERSION}-windows-x64.zip`, each with a matching `.sha256`, plus the matching four `dartclaw-workflow-v{VERSION}-<target>` archives with the same extensions and their own `.sha256`; `SHA256SUMS.txt` must cover all eight archives. Each archive must contain `VERSION` and its matching executable under `bin/`, contain no SQLite native library or mapping, and include only the selected native embedding libraries documented by its manifest.
- Lean archive layout: each archive contains `VERSION`, `bin/dartclaw-workflow` (or `.exe`), no SQLite asset, and only its documented optional native embedding files.
- Homebrew: approve the `Release Binaries` workflow's `homebrew` job in the `distribution-publication` environment, confirm both rendered formulas reached `DartClaw/homebrew-dartclaw`, then verify co-installation with the documented fully qualified names, `brew install DartClaw/dartclaw/dartclaw DartClaw/dartclaw/dartclaw-workflow && dartclaw --version && dartclaw-workflow --version`, because Homebrew 7 refuses a bare `brew install dartclaw` from the untrusted tap. If the environment secret is absent, render with `dart run dev/tools/render_homebrew_formula.dart` and publish manually. A successful job that reports skipping publication is not publication evidence; the same applies to Scoop.
- Scoop: confirm the `scoop` job rendered each published Windows ZIP checksum into its own manifest in `DartClaw/scoop-dartclaw` (`bucket/dartclaw.json`, `bucket/dartclaw-workflow.json`), then follow [Windows Scoop Qualification](../testing/scenarios/windows-scoop.md) for the install/version/update/uninstall audit on Windows x64 for both, including co-installation with `scoop install dartclaw/dartclaw dartclaw/dartclaw-workflow && dartclaw --version && dartclaw-workflow --version`. If publication fails, render with `dev/tools/render_scoop_manifest.dart` (adding `--artifact dartclaw-workflow` for the lean manifest) and publish manually.

Consolidate `dev/specs/<version>/prd.md` into the cycle's record. Include story outcomes, useful implementation
observations and release evidence. Summarize standalone stories and interlude PRDs under *Adjacent & interlude
work*. Replace the private proposal with the consolidated public PRD and archive its designs and research
beside it. Verify the archive and return unfinished work to private planning before removing the milestone
directory and its `.gitignore` exception. See [Spec Lifecycle](SPEC-LIFECYCLE.md).
If consolidation exceeds the doc-cuts limit, include `Docs-Cut: <reason>` in the consolidation commit and the final squash message. On `main` the gate checks only the squash commit.

Then bump in a single commit:
- `dartclawVersion` in `packages/dartclaw_runtime/lib/src/version.dart`
- **every** publishable `packages/*/pubspec.yaml` `version:` field plus `apps/dartclaw_cli/pubspec.yaml` (lockstep — see `dev/guidelines/DART-PACKAGE-GUIDELINES.md` § Workspace-Wide Versioning Policy)
- `version` in both canonical Homebrew templates `package/homebrew/dartclaw.rb` and `package/homebrew/dartclaw-workflow.rb` (lockstep with `dartclawVersion`)
- `version` and concrete install-time URL in both canonical Scoop manifests `package/scoop/dartclaw.json` and `package/scoop/dartclaw-workflow.json` (lockstep with `dartclawVersion`)
- `version` of the `dartclaw` plugin entry in `.claude-plugin/marketplace.json`, and `version` in `plugin/.claude-plugin/plugin.json` and `plugin/.codex-plugin/plugin.json` (lockstep with `dartclawVersion`)
- `$id` in `schemas/dartclaw.schema.json`: regenerate after the version bump with
  `dart run packages/dartclaw_kernel/tool/generate_config_schema.dart`; never edit it by hand
- CHANGELOG and "Current through" markers in docs. Only the section being
  released changes: a shipped release's section is a record, never edited to match the new code (0.25.0 rewrote a
  0.24.0 bullet and so recorded a breaking config change under the release that documented the old form)
- The CHANGELOG's top heading is `## [<version>] - YYYY-MM-DD` in the same commit as the pins above. Read the actual
  date with `date +%Y-%m-%d`; never use `Unreleased`, including between releases. State and roadmap notes cite the
  section as `CHANGELOG § <version>` from the pin on.

`dev/tools/check_versions.sh` enforces every pin above except the schema `$id` — the pubspecs, `version.dart`, both
Homebrew formulas, both Scoop manifests including each manifest's concrete install-time URL, the three plugin version
fields, and the CHANGELOG's top heading. The local fitness runner, release check `versions` gate and the tag workflow's *Verify release version lockstep*
step all run it, so a drifted packaging pin or a heading left at `[Unreleased]` past the pin fails the build instead
of shipping a formula or manifest naming assets that do not exist for that tag. The `$id` is held by the schema
generator's `--check`, which the fitness suite runs.

## Release sequence (squash-merge pattern)

Development happens directly on `feat/<version>` — no nested sub-branches for individual fixes/stories; the branch squash-merges as one unit.

1. **Scope-frozen** commit on `feat/<version>` – final version pins and CHANGELOG entry, verified private archive and finished planning file cleanup. Assemble review evidence and run only missing or affected checks. The dry run above is required if this release touched the release-workflow surface. Do not push each preparation fix for CI.
2. **Squash-merge** to `main` with the release-style message, including any required `Docs-Cut: <reason>` line. Compare the final candidate with the evidence inputs, run cleanup/version/whitespace checks, and fill any coverage gaps. Push once, then run `release_check.sh --version <version> --gate ci` after its Checks run is green. Require coverage of every gate in the ledger, all selected manual checks, and an exact-SHA green CI receipt. `--status` must exit 0 only when using the runner for all gate evidence; reused review evidence is recorded in the ledger, never relabelled as a fresh receipt.
3. **Tag** annotated `v<version>` from the squash commit; push tag.
   The release workflow stages eight archives across four native targets privately. Only after every build and the staged Windows
   installer test pass does one job publish the archives, their checksums, and aggregate `SHA256SUMS.txt`. Homebrew and
   Scoop publication starts only after that job succeeds.
4. **Delete the remote feature branch; retain the local `feat/<version>` branch as the release-development archive.**
5. **Branch `feat/<next>`** from the squash commit. Record the release in the private roadmap. Open only the newly active milestone under `dev/specs/` and allow that directory in `.gitignore`. The tag identifies the released commit.

**`main` carries exactly one commit per release. Never push a follow-up commit to it.** A job that never got a runner
(GitHub annotates it "not acquired by Runner", most often `macos-arm64`) is not a build failure: re-run the failed jobs
of the same run (`gh run rerun <run-id> --failed`), because nothing publishes until every build has passed. When the tag build fails, fix on the branch, re-squash the whole tree onto the same parent, force-push `main`, and move the tag — and only while nothing has been published. Once `Publish release assets` has run, the tag is frozen and the fix is the next patch version instead. Amending after publication would leave installed artifacts pointing at a commit that no longer exists.
