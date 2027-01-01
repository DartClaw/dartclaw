# Recipe 4: Knowledge Inbox

## Overview

Drop source files into a watched folder and let DartClaw extract durable knowledge from them automatically. Each file is processed through a bounded cron-session extraction turn that produces synthesized memory observations, a wiki page with provenance frontmatter, and temporal knowledge-graph facts. The original file moves to `processed/` on success or `quarantine/` after exhausting retries.

## Features Used

- [Knowledge inbox config](../configuration.md#full-config-reference) -- `knowledge.inbox.*` controls the drop folder, size limit, scan interval, retry/quarantine, extraction effort, and delivery
- [Memory](../workspace.md) -- synthesized findings are captured through `memory_observe` with `role='observation'` and host-bound inbox provenance
- [Wiki](../workspace.md) -- each processed file produces a wiki page under `<data_dir>/workspace/wiki/` with source-provenance frontmatter
- [Temporal KG](../workspace.md) -- extracted entity/predicate/value facts are stored in the knowledge graph (when enabled)
- [Wiki lint](../configuration.md#full-config-reference) -- the optional `knowledge.wiki_lint` job audits the wiki for broken links, unreachable pages, and provenance gaps
- [Delivery modes](../scheduling.md#delivery-modes) -- `announce`, `webhook`, or `none` for run-completion reports

## Configuration

Add this to your `dartclaw.yaml`:

```yaml
# --- Knowledge jobs (opt-in) ---
knowledge:
  inbox:
    enabled: true
    interval_minutes: 5        # how often the inbox folder is scanned
    max_bytes: 1048576         # 1 MiB per file (files larger than this are skipped)
    retry_attempts: 2          # processing attempts before quarantine
    processed_retention_days: 30   # days to keep files in processed/ before deletion
    delivery_mode: announce    # none | announce | webhook
    effort: medium             # reasoning effort for the extraction turn
    domains: [eng]             # optional labels for new wiki pages and facts

  wiki_lint:                   # optional: audit wiki health on a schedule
    enabled: false
    interval_minutes: 60
    delivery_mode: announce
```

You only need `enabled: true` to start. The example `knowledge.inbox.domains` labels newly created wiki pages and
all new facts from extraction. Omit it to leave them unlabelled. The inbox keeps an existing page's labels and
[refuses a merge](#wiki-slug-collisions) that would give the source a wider audience. Evidence drops use their own record labels.

## Inbox Drop Folder

When the server starts with `knowledge.inbox.enabled: true`, it watches:

```
<server.data_dir>/workspace/inbox/
```

Drop files here and the scanner picks them up on the next interval tick. Subdirectories within `workspace/` are also created automatically: `processed/`, `quarantine/`, `skipped/`, and `wiki/`.

### Supported file types

| Extension | Notes |
|-----------|-------|
| `.md` | Markdown |
| `.txt` | Plain text |
| `.json` | JSON object or array |
| `.ndjson` | Newline-delimited JSON for extraction |
| `*.evidence.jsonl` | Attributed evidence records |

The inbox leaves `*.tmp` files in place so a writer can finish before renaming them. Other unsupported files, including `.pdf` and ordinary `.jsonl`, move to `skipped/` with an explanation.

### Size limit

Extraction files larger than `max_bytes` (default 1 MiB) are skipped. Evidence drops have a separate 16 MiB raw-file limit. An oversized evidence drop moves to quarantine with both sizes in its reason.

### Stability window

The scanner waits 10 seconds after detecting a file and re-checks its size. If the file is still changing (e.g. a download in progress), it is skipped for the current scan and retried next interval.

## Processing Lifecycle

```
inbox/my-notes.md
  │
  ├── validate (extension, size, stability)
  │     └── fail → skipped/ (terminal)
  │
  ├── extraction turn (bounded cron session, 1 turn, no tools)
  │     └── memory findings, wiki page, KG facts
  │
  ├── check the audience of any existing page at the chosen slug
  │     └── wider than the source → quarantine
  │
  ├── merge turn (only for a compatible existing page;
  │   its own bounded cron session, 1 turn, no tools)
  │     └── integrated | unchanged | new, plus the merged body
  │
  ├── durable writes, once the merge is settled
  │     ├── memory findings  →  memory observations (role: observation)
  │     ├── wiki page        →  workspace/wiki/<slug>.md  (provenance frontmatter)
  │     └── KG facts         →  temporal knowledge graph (if KG is enabled)
  │
  ├── success → processed/my-notes.md
  │               (deleted after processed_retention_days)
  │
  └── failure (all retry_attempts exhausted)
        → quarantine/my-notes.md
           quarantine/my-notes.md.error.json  (attempt count, error, timestamp)
```

Each turn gets its own bounded cron session (visible in the web UI sidebar under the job id), so the merge turn never reads the extraction turn's context. Both run with no outbound tools – the agent synthesizes and merges from the documents in its prompt alone.

The inbox is an owner-configured publication pipeline. Only the accepted synthesized observation, wiki page, and KG
facts cross into durable knowledge after validation and merge settlement. The raw input remains an inbox/processed or
quarantine artifact; it is not a `context_research` source and is never exposed to named agents or MCP clients through
that tool. Published KG reads and citations report a fact as published rather than revealing its private source field.
Personal-memory findings remain in the owner's corpus, while the wiki and KG outputs join the shared published surface.

### Extraction output

The extraction turn produces a structured JSON payload with three sections:

- **`memory_findings`** – one or more synthesized summaries, each captured as an observation prefixed with `Synthesized inbox finding from inbox/<filename>:`
- **`wiki_page`** – a slug, title, body, and confidence level (`high` / `medium` / `low`) written to `workspace/wiki/<slug>.md` with YAML frontmatter recording provenance, sources, confidence, and timestamps
- **`facts`** – temporal entity/predicate/value triples with ISO-8601 `valid_from` (required) and optional `valid_to`, inserted into the KG; conflicting facts are surfaced in the run report and excluded from the insert

Verbatim reproduction of the source is rejected at validation – the agent must synthesize, not copy. The check requires the *entire* normalized source as one contiguous substring, so a faithful restatement does not trip it; an output that does is a copy, and the file is quarantined (see [Troubleshooting](#troubleshooting)).

The extraction contract asks for complete transfer, not compression: a curated source should reach the wiki page with its named concepts, frameworks, enumerated lists, and citations intact. The instruction itself is the substantive half of that – over-compression is an instruction-following failure, and "completeness outranks brevity" is the instruction. `knowledge.inbox.effort` buys the turn more deliberation, which is a different lever: it does not raise an output ceiling, because the synthesis has to land in one assistant message either way.

### What the coverage report can and cannot tell you

`coverage` is source bytes against synthesized bytes, per file (`coverage: lossy.md 14.2KB->3.1KB (22%)`). It is the one coverage signal no prompt can talk around, and it measures the extraction turn's own synthesis – never the page it was merged into, which would credit this source with everything earlier batches contributed. There is no single right ratio – raw meeting notes should compress hard, an already-curated batch should not – so read it against the kind of source you are feeding, and calibrate per corpus rather than per run.

For the first two or three batches of a new source set, compare `workspace/wiki/<slug>.md` against the source still sitting in `processed/`. Note the clock: `processed/` purges at `processed_retention_days` (default 30), so the evidence that comparison needs expires.

If a large source cannot reach acceptable coverage at any effort setting, the binding constraint is the single-turn output budget rather than deliberation, and the fix is to split the source before dropping it in. Chunking inside the pipeline is not implemented.

### Wiki slug collisions

The extraction turn chooses the slug. Before merging into an existing page, DartClaw checks whether every
reader of that page could read the source's synthesized output under `knowledge.inbox.domains`. A single matching
label grants access, so every label on the page must be in the inbox list unless the source is `public`.
For example, an `[eng]` source can update an `[eng]` or unlabelled page. A `[sales]`, `[eng, sales]` or
`[public]` page would expose the synthesis to other readers. The file goes directly to quarantine without
a merge turn, observation or fact. An unlabelled source can update only unlabelled pages.

For an eligible collision, a second, page-scoped **merge turn** receives the stored body and new synthesis
as data and returns one of three declarations.

| Declaration | What DartClaw writes | Run summary |
|-------------|----------------------|-------------|
| `integrated` | the merged body replaces the stored body, under the page's existing title heading | `(integrated)`, or `(integrated, removed: …)` when the merge declared what it dropped |
| `unchanged` | nothing but the `sources` union – no content and no authorship field moves | `(unchanged, no new content)` |
| `new` | the new synthesis is appended under a `## Supplement from <source> (<date>)` heading, as before | `(supplement)` |

All three outcomes keep the stored `domains` value, including an invalid hand edit. Any new facts from the source
get the configured default.

The model declares *how* to merge; DartClaw decides whether the declaration is admissible and performs the write. A declaration it cannot read – no `merge` value, one it does not recognise, one naming a different page, or an `integrated` with no body – quarantines the source with that reason and leaves the stored page untouched. So does an `integrated` body under **80%** of the stored body's size that declares nothing removed: the page is the only copy of every prior batch, so a merge that silently drops most of it is refused. That floor is fixed in the code, not a config key.

DartClaw rechecks the reviewed page before writing memory and facts and again at wiki replacement. If the
page changed, the inbox preserves that edit and quarantines the input. Check existing observations and facts
before resubmitting. A late change or a failed wiki write can leave those earlier writes in place.

The frontmatter `sources` list combines the stored and new sources. A page whose stored `provenance` differs from the writer's -- a hand-authored page an inbox batch merged into -- becomes `hybrid` rather than being relabelled as machine-authored, which keeps it ranked and labelled as trusted in search. A stored `provenance` value outside that vocabulary – anything this pipeline did not author and does not recognise – is written back untouched rather than promoted, and the wiki lint job reports it so you can classify it yourself. `confidence` becomes the weaker of the stored and incoming values, because a page mixing a curated section with a machine merge is only as strong as its weakest part; a stored value outside `high` / `medium` / `low` is written back untouched – the same rule as provenance – and the wiki lint job reports it as invalid. Frontmatter keys the pipeline does not own (`contradicts`, `related`, and anything you added by hand) are carried through unchanged.

Re-dropping a source the page already covers yields `unchanged`: the body is untouched and the file gains no section. A source new to the page is still added to `sources`, because its knowledge is demonstrably on the page. That is also what makes a retried ingestion safe – both model turns are retried, the durable writes run once.

A stored page the pipeline cannot parse – an unterminated frontmatter block, a leading `---` block whose content is not a YAML mapping, a file that is not valid UTF-8 – is **refused, never rewritten**. The inbox source quarantines with an error naming the wiki page, because the page is what you have to repair.

### Knowledge-graph contradiction handling

If an extracted fact conflicts with an existing KG entry (same entity + predicate, overlapping time interval, different value), the conflicting fact is excluded and reported in the run summary. It is never silently discarded.

## Evidence Drops

Place `<name>.evidence.jsonl` in `workspace/inbox/` to store attributed records from a source such as a repository log. Evidence ingestion writes records directly to PostgreSQL. It starts no model turn and writes no wiki page, knowledge-graph fact, or memory finding. Raw drops are excluded from the Knowledge Hub inbox list and inbox source reads.

The first line gives one `source` and a `mode` of `snapshot` or `append`. Each line after it gives a record with `external_id`, `body`, `url`, `author`, and `created_at`. Use an absolute HTTP or HTTPS URL and an ISO-8601 time with its offset. A record may also include `title`, a `domains` list, a `metadata` object, and `source` if it matches the header. The record keeps its own labels, or is unlabelled when they are absent. The file allows one final newline. Blank lines, unknown keys, and duplicate IDs are errors.

```jsonl
{"source":"git:dartclaw","mode":"snapshot"}
{"external_id":"8f2c","title":"Add inbox examples","body":"Document the evidence drop format.","url":"https://example.test/dartclaw/commit/8f2c","author":"Kim Example","created_at":"2026-11-01T10:00:00Z","domains":["eng"]}
```

A snapshot adds new records, updates changed ones, and tombstones current records absent from the file. An append adds and updates records while leaving absent records alone. Either mode restores a tombstoned record when it reappears. A snapshot with no records requires `"wipe":true` in its header. Use it only to tombstone the whole source.

The complete public locator `evidence:<escaped-source>:<escaped-external-id>` can use up to 2,048 ASCII bytes, including both separators and all percent escapes. A longer identity quarantines the entire drop and the error identifies the line. An append checks only the supplied identities. Repeating an unchanged append repairs missing lexical chunks under the stored attribution and labels. For native Slack channel sources, a snapshot also preserves absent history. Use the [offline edit command](../slack.md#correct-or-withdraw-slack-evidence) to correct or withdraw an earlier message.

The inbox claims each stable evidence drop by moving it under `inbox/.evidence-processing/`. A producer can then publish a new drop at the original path without replacing the file in progress. The inbox checks evidence drops before extraction files and applies them in modification-time order, breaking ties by file name. It moves a successfully applied drop to `processed/` and reports its counts in one line:

```text
evidence: repo-log.evidence.jsonl source=git:dartclaw mode=snapshot inserted=1 updated=0 unchanged=0 restored=0 tombstoned=0
```

A malformed drop changes no records and moves to `quarantine/` with an error naming the first offending line. A PostgreSQL write failure keeps the drop and later drops for that source in the inbox for the next run. The next run also picks up claims left by a restart. The run reports which drop failed and which ones are waiting.

## Evidence Feeds

The built-in [Slack history feed](../slack.md#history-feed) publishes append drops of channel messages and thread replies. Configure its channels and labels under `channels.slack.history_feed`.

A scheduled shell job can publish an evidence drop with `output: inbox:<name>.evidence.jsonl`. Use snapshots for this fixed filename. Each successful run atomically replaces a drop still waiting at that path.

### Worked example: commit history as evidence

Install `git` and `python3` 3.8 or later on the host. Save the script below as `commit-evidence.py`. Use `command -v python3` to find the interpreter's absolute path.

```python
import json
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlsplit

if len(sys.argv) < 3:
    sys.exit("usage: commit-evidence.py <repository> <commit-url-base> [<label> ...]")

repository, base, *labels = sys.argv[1:]
base = base.rstrip("/")
try:
    url = urlsplit(base)
    valid_base = url.scheme in ("http", "https") and url.hostname and not (url.query or url.fragment)
except ValueError:
    valid_base = False
if not valid_base:
    print("commit-url-base must be an HTTP or HTTPS repository URL without a query or fragment", file=sys.stderr)
    sys.exit(2)

repo = Path(repository).resolve()
log = subprocess.check_output([
    "git", "-C", str(repo), "log", "-z", "-n", "1000",
    "--encoding=UTF-8", "--no-show-signature", "--format=%H%x00%an%x00%aI%x00%B",
])
fields = log.decode("utf-8", errors="replace").split("\0")[:-1]
if not fields or len(fields) % 4:
    sys.exit("git log returned no complete commits")

lines = [json.dumps({"source": "git:" + repo.name, "mode": "snapshot"})]
for index in range(0, len(fields), 4):
    sha, author, created_at, message = fields[index:index + 4]
    message = message.rstrip("\n")
    record = {
        "external_id": sha,
        "title": message.partition("\n")[0],
        "body": message or "(no commit message)",
        "url": f"{base}/commit/{sha}",
        "author": author,
        "created_at": created_at,
    }
    if labels:
        record["domains"] = labels
    lines.append(json.dumps(record))

sys.stdout.write("\n".join(lines) + "\n")
```

Add this entry to `dartclaw.yaml`, substituting the three local paths, repository URL, and domain labels. Restart DartClaw to load the job.

```yaml
knowledge:
  inbox:
    enabled: true
scheduling:
  jobs:
    - id: repo-log-evidence
      type: shell
      schedule: "0 * * * *"
      command:
        - /usr/local/bin/python3
        - /opt/dartclaw/commit-evidence.py
        - /opt/repos/dartclaw
        - https://github.com/DartClaw/dartclaw
        - eng
      output: inbox:repo-log.evidence.jsonl
```

The snapshot covers the latest 1,000 commits. When a commit leaves that window, the next snapshot tombstones its record. Keep each fed repository in a directory with a distinct name, since the directory name determines the evidence source. Stdout remains subject to the shell job's 16 MiB limit.

## Wiki Lint

When `knowledge.wiki_lint.enabled: true`, a separate scheduled job audits the wiki on the configured interval. Every category is a structural claim the pass can check for itself:

- **Missing links** – internal `.md` links that point to non-existent pages, and links whose target lies outside `wiki/` (reported as `(outside wiki)` – page bodies are model-authored, so an out-of-tree link is never followed). A `#section` anchor after the path is understood and does not hide the link
- **Orphan pages** – pages no other page links to, so nothing in the wiki reaches them (excluding `README.md`; a page's link to itself does not count). Expect these while a wiki is young: an inbox-written page is only reachable once you link it from somewhere
- **Provenance inconsistencies** – pages missing required frontmatter fields, with an invalid confidence or `last_updated` value, with a `provenance` outside the vocabulary search ranks, with frontmatter this pipeline cannot parse, or carrying a `## Supplement from <source>` heading naming a source the page never recorded
- **Unlabelled pages** are listed and counted when they have no valid labels, including invalid hand edits. The category appears only while any MCP client entry or allowlist row has `domains`, including `[]`. [Reader visibility](../context-engine.md#what-each-caller-sees)
- **KG contradictions** – open conflicts between the knowledge graph entries

The lint result is delivered via `knowledge.wiki_lint.delivery_mode`.

**This job is off by default.** It is the only surface that names a page whose frontmatter or links have drifted, so enable it alongside `knowledge.inbox` once your wiki has more than a handful of pages.

## Delivery Modes

Both `knowledge.inbox` and `knowledge.wiki_lint` support:

| Value | Behavior |
|-------|----------|
| `none` | Job runs silently; result logged server-side |
| `announce` | Run-completion summary posted to the active session or channel |
| `webhook` | Summary delivered to the configured webhook |

## Customization Tips

- **Scan more or less frequently**: Adjust `interval_minutes`. The default of 5 minutes suits most drop-folder workflows.
- **Increase size limit**: Raise `max_bytes` for larger reference files. The limit is per-file, not per-run.
- **Tune retries**. `retry_attempts` covers only extraction and merge turns. After admission the server keeps the settled plan with its claim and resumes from confirmed destinations.
- **Reopen processed originals**. Keep the processed locator from the owner’s inbox view. On a name collision the server prefixes the later original with its claim ID. `processed_retention_days` runs separately from each successful processing date. Raw evidence JSONL stays outside the reader.
- **Raise extraction fidelity**: Increase `effort` for dense or already-curated batches, and read the run report's `coverage:` ratio to see what actually landed.
- **Filter irrelevant topics**: Add a `## Not Relevant` section to your workspace `USER.md` – the extraction prompt reads it and omits those topics unless they provide essential supporting context.
- **Disable wiki lint**: Leave `knowledge.wiki_lint.enabled: false` (the default) if you only need memory/KG output.

## Troubleshooting

**File stays in `inbox/` after scan**
- Check server logs for the `knowledge-inbox` job – every run writes its full summary there, and files still changing within the stability window are deferred, not skipped.
- Verify the file extension is `.md`, `.txt`, `.json`, or `.ndjson`.

**File moved to `skipped/`**
- Unsupported extension (including `.pdf`) or file exceeded `max_bytes`.
- Check the skipped entry name – the reason is logged alongside the filename in the run summary.

**File moved to `quarantine/`**
- The extraction failed on every attempt, or a durable write failed. Read `quarantine/<filename>.error.json` for the error and attempt count.
- Common causes: extraction turn returned no findings, verbatim source reproduction detected (by either turn), an unsupported `confidence` value, malformed KG fact dates, a merge declaration DartClaw could not read, or a merge refused for shrinking the stored page without declaring a removal.
- `wiki page wiki/<slug>.md cannot be read` means the fault is in the **stored page**, not in your source: its frontmatter block is unterminated, is not parseable YAML, or the file is not valid UTF-8. Ingestion refuses rather than overwriting it. Repair or remove that page and re-drop the source. A page whose frontmatter this pipeline does not recognise is fine – it is merged and its keys preserved.
- `archive pending` means the records committed and the claimed file is waiting to move. Repair write access to `processed/` and run the inbox again. The saved receipt checks the claim and bytes before archiving.

**Wiki page not appearing**
- Confirm the extraction turn produced a non-empty `wiki_page.body` – an empty body is a quarantine signal.
- Check the run summary in the cron session (web UI sidebar) for contradiction or validation details.

**No memory observations captured**
- If the extraction returned findings but none are visible in memory search, check that `memory.enabled` is not set to `false` in your config.

## Gotchas & Limitations

- **No real-time watch**: Processing is periodic, not inotify-based. Files dropped between scans are picked up on the next interval tick.
- **Interrupted imports**. Keep the workspace, inbox staging directories and PostgreSQL backup together. On restart the server checks observation witnesses and exact page contents. The graph transaction includes its fact IDs. If a later edit prevents verification, retain both versions and the import ID from the skipped report. Keep the original in place for offline inspection. Resume a missing write only with independent proof that it never took effect and can no longer arrive.
- **KG storage is optional**: When the temporal KG service is not wired (e.g. in minimal deployments), `facts` from the extraction are ignored without error.
- **`announce` delivery**: Posts a run summary to the active session or channel – processed/skipped/quarantine counts plus the `wiki merges` and `coverage` lines. The same summary is written to the server log on every run, so it survives `delivery_mode: none` and a run nobody was watching. It does not push individual memory findings – query memory or the wiki directly to review extracted content.
