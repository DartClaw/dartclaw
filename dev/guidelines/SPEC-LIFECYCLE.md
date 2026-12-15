# Spec lifecycle

Only the active milestone lives in `dev/specs/<version>/`. The PRD defines its scope, the story rows in
`plan.json` track execution and the [changelog](../../CHANGELOG.md) records releases. Maintainers keep
milestone sequencing, future drafts, backlogs, competitive analysis and original research private.

## Start a milestone

1. On the milestone branch, allow only its directory under `/dev/specs/*` in the root `.gitignore`.
   Use the [product](../PRODUCT.md) and [decisions](../DECISIONS.md) to check scope. Bring over only the
   agreed requirements and evidence safe to publish. Review links, screenshots and example data for
   personal information, credentials and private planning details before committing.
2. Write `prd.md` with `andthen:clarify` and keep any `intent.md` beside it. Put all feature-specific
   material in the milestone directory. Use `mockups/<feature>/` for the frozen pages, assets, inventory,
   design gaps and validation report. Use `research/` for the studies or extracts needed to verify the
   design, with an `INDEX.md` linking them. Link shared design tokens, architecture decisions and reusable
   testing guides in place.
   In PRDs and related specs, write paths from the public repository root. Keep local Markdown links
   relative to their document. Cite private sources by title, date or milestone and section. Include
   enough evidence to verify the requirement without access to the original.
3. Run `andthen:plan` in the public checkout. Keep `plan.json` and one feature implementation spec (FIS)
   per story together. Use repository-relative paths for the PRD, plan header, anchors, sources and assets.
   Each story's `fis` is relative to the plan. Check every reference from a public checkout alone.
   Include the required changes to operator and contributor documents.

## Implement and qualify

Once implementation starts, `dev/specs/<version>/prd.md` is authoritative. Record scope changes there.
Run `andthen:exec-plan` against the plan directory or a story file, or pass the PRD or story path to
the [maintainer workflows](../tools/dartclaw-workflows/README.md). Commit inputs before running a workflow
that creates a worktree. Update the governing story and its plan row in place, with one writer for the plan.

When external behavior has only been exercised with fakes, run the first complete path live in the
qualification profile before starting the remaining waves. Record what worked, failed or was unavailable.
Keep the milestone runbook and qualification ledger beside the plan. Put reusable procedures under
[testing](../testing/) and local logs, screenshots and review output under `.agent_temp/`.

## Close a milestone

During [release preparation](RELEASE_PREPARATION.md), consolidate the cycle in `dev/specs/<version>/prd.md`.
Include each story's outcome, deviations, useful commit references, implementation observations, deferred
decisions and qualification results. Capture standalone stories and interlude PRDs under *Adjacent &
interlude work*. Promote durable lessons to [Learnings](../LEARNINGS.md).

Return unfinished work to private planning. Replace the private proposal with the consolidated public PRD.
Archive its mockups, research and other feature-specific files beside it. Preserve the relative layout,
repair links to shared public documents and verify the archived pages, assets and references. If the
archive cannot be verified, keep the public originals and report what is missing.

After verification, remove the completed milestone directory and its `.gitignore` exception before
the release squash. Keep shared documents in place. The maintainer updates the private roadmap at release.
