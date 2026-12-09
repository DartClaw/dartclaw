<!-- Everything above § DartClaw mirrors `guidelines/dart-packages.md` in the maintainer's home repo; put DartClaw-only rules under § DartClaw. -->
# Dart Package Guidelines

Structuring, versioning, and publishing Dart packages, checked against dart.dev and pub.dev on 2026-11-25. Code style: `DART-EFFECTIVE-GUIDELINES.md`.
Sources: [package layout](https://dart.dev/tools/pub/package-layout), [workspaces](https://dart.dev/tools/pub/workspaces), [dependencies](https://dart.dev/tools/pub/dependencies), [publishing](https://dart.dev/tools/pub/publishing), [scoring](https://pub.dev/help/scoring).


## Layout

- `pubspec.yaml`, `lib/<package>.dart` (the public API), `lib/src/` (implementation), `test/`, `example/`, `LICENSE`, `README.md`, `CHANGELOG.md`, `analysis_options.yaml`. Optional: `bin/` (executables), `tool/`, `benchmark/`, `doc/`, `integration_test/`.
- Nothing outside the package imports `package:<pkg>/src/…` (`implementation_imports` flags it).
- The main library exports with `show` lists, so a new symbol in `src/` never becomes API by accident. Use conditional exports or imports for platform-specific code.
- Commit `pubspec.lock` for an application, never for a library package.

### Pub Workspaces

- The root `pubspec.yaml` lists members under `workspace:`, and each member declares `resolution: workspace`. The workspace resolves once into one root `pubspec.lock` and `.dart_tool/`; run `dart pub get` at the root.
- Each member keeps its own `environment: sdk:`, so its own language version: raise them together. `dart migrate` bumps only the root (Dart 3.14).


## Public API

- Export only what users need; keep internal types and helpers unexported.
- `final class` unless the class is designed for subclassing; `sealed` for a closed hierarchy users switch over.


## pubspec.yaml

```yaml
name: my_package          # [a-z0-9_], a valid identifier; check pub.dev for availability
version: 1.0.0
description: >-           # 60–180 characters
  One sentence on what it does.
environment:
  sdk: ^3.13.0
repository: https://github.com/user/my_package
issue_tracker: https://github.com/user/my_package/issues
topics: [templating, html]  # up to 5
```

`environment: sdk:` sets the package's **language version**, which gates language features and formatter style, and it is the floor every consumer must meet. Raise it for a feature you need, not by reflex. `homepage`, `funding`, `platforms:` (only to override detection), and `screenshots:` are optional.


## Dependencies

### Version Constraints

- Caret constraints (`^1.4.0` means `>=1.4.0 <2.0.0`; `^0.4.2` means `>=0.4.2 <0.5.0`). Never `any`, never an open upper bound.
- List only direct dependencies, each in `dependencies:` (shipped) or `dev_dependencies:` (tests, lints, codegen).
- A published package depends only on hosted pub.dev and SDK packages: no `path:` or `git:`.
- Every dependency is a liability: prefer the SDK, and avoid young or single-maintainer packages unless nothing else fits.


## Versioning

- Semver. Below 1.0.0 the minor version is the breaking one (`0.4.x` → `0.5.0`), which is how caret constraints read it. Go to 1.0.0 when the API is stable.
- Pre-releases sort `1.0.0-dev.1` < `-alpha.1` < `-beta.1` < `-rc.1` < `1.0.0`.
- A published version is permanent. pub.dev can retract one within 7 days of publishing, and mark a package discontinued; fixes ship as a new version.


## Doc-Comment Directives (Dart 3.13+)

```dart
/// <callout-box type="note">Not thread-safe – one parser per isolate.</callout-box>
///
/// {@example example/parse.dart}
```

- `<callout-box type="…">` is styled by pub.dev (dartdoc 9.0.7+) and renders plain in older local `dart doc`.
- `{@example <path>}` takes one path and an optional `lang=`. Prefer a compiling file in `example/` over a fenced block, because the analyzer keeps it from rotting. Region extraction is newer than some bundled dartdoc versions: run `dart doc` before relying on it.


## README and CHANGELOG

- README: a one- or two-sentence description first, then badges, a screenshot for anything visual, features, installation, a usage example, limitations (platforms, minimum SDK), and links to API docs, contributing, and the license.
- CHANGELOG: one `## <version>` section per release, newest first, same heading level throughout. Mark breaking changes (`**Breaking:**`) with migration steps, and reference issue numbers.
- A workspace package that is not published keeps a one-line `CHANGELOG.md` pointing to the repository's changelog until it is published.


## Publishing

pub.dev scores five categories: Dart file conventions, documentation (API docs and an `example/`), platform support, static analysis (errors, warnings, lints, formatting), and up-to-date dependencies. [pub.dev/help/scoring](https://pub.dev/help/scoring) is the current model.

Before publishing:

1. `dart analyze`, `dart test`, and `dart doc` run clean.
2. `dart pub outdated` shows no stale dependency you could take.
3. `CHANGELOG.md` has the new version, and `example/` runs.
4. `dart pub publish --dry-run` passes. It checks the pubspec, `path:`/`git:` dependencies, and size (stay under 100 MB gzipped, 256 MB unpacked).

Then `dart pub publish`, or tag for automated publishing:

- Enable it on the package's pub.dev Admin tab with the repository and a tag pattern such as `v{{version}}`.
- Reuse setup-dart's workflow. Pin it by SHA: from v1.8.2 it uploads one fixed-name artifact (`package-archive`), so two publish jobs in one run collide.

```yaml
on:
  push:
    tags: ['v[0-9]+.[0-9]+.[0-9]+']
jobs:
  publish:
    permissions:
      id-token: write
    uses: dart-lang/setup-dart/.github/workflows/publish.yml@<sha> # vX.Y.Z
```

Publish under a verified publisher (pub.dev → Create Publisher, domain verified through Google Search Console), so pub.dev shows the domain instead of a personal email.

### .pubignore

A `.pubignore` in a directory replaces that directory's `.gitignore` for publishing, so repeat the `.gitignore` entries you still need. Typical additions: `.github/`, `.vscode/`, `.idea/`, `tool/`, `benchmark/`, `doc/`, `.agent_temp/`, `pubspec_overrides.yaml`. Never publish secrets or large binaries.


## DartClaw

### Workspace-Wide Versioning Policy

Every pubspec that `dev/tools/check_versions.sh` lists (all of `packages/*` plus `apps/dartclaw_cli`; not `dev/fitness`) `dartclawVersion` in `packages/dartclaw_runtime/lib/src/version.dart`, and the Homebrew formulas and Scoop manifests under `package/` that the script also checks carry the one release version.

- Bump them all in one commit when the release is tagged, never one package as its breaking change lands.
- `check_versions.sh` must pass before tagging; `release-binaries.yml` runs it.
- Lockstep sets which packages bump; semver sets how far.
- Diverging one package's version is a policy change and needs an ADR. Lockstep keeps one version axis instead of a cross-package compatibility matrix while the packages co-evolve before 1.0.

### Publishing State

Every workspace pubspec is `publish_to: none`, and `dev/adrs/008-sdk-publishing-strategy.md` records what publishes when. So each package's `CHANGELOG.md` is the pointer to the root `CHANGELOG.md`, and the root `pubspec.lock` is committed, because the workspace ships the CLI.
