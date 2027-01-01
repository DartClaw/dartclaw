# ADR-077: Named config entries are closed by default and written by entry

## Status

Accepted 2026-12-26 for 0.33.

## Context

DartClaw refuses an unknown top-level or section key at startup and through the config API. Inside a named entry it
did not: a misspelt `denied_tools` under `agent.agents.<id>` loaded and dropped the restriction. The entry shape could
not say whether extra keys were legal, and `providers.<id>` takes extra keys on purpose.

Writing a map of entries replaced the whole YAML node. A `PATCH` that named one provider deleted the others.

## Decision

1. **An entry shape is closed unless it declares itself open.** `ConfigEntryShape.isOpen` is that declaration and
   `undeclaredKeys` the only check. The load sweep, `ConfigValidator` and scheduled-job writes call it. Only
   `providers` is open. Free-keyed maps (`env`) and opaque values (`output_schema`) are not judged.
2. **A key a released version accepted and nothing reads today loads with a warning** as a `ToleratedLegacyKey`,
   where `*` stands for any entry. The config API refuses to write it.
3. **Writing a map field merges by entry name** in `ConfigWriter.updateFields`. A named entry replaces that entry
   whole, `null` deletes it and an absent entry stays. Lists replace.

## Consequences

- A misspelt entry key stops startup and names its full path. A running server keeps its configuration on reload.
- A parser that reads a new entry key must declare it in the same change.
- A client that relied on omission to delete an entry must send `null`.
- To change one field of an entry, a client sends the whole entry.

## Alternatives Considered

- **Warn on an unknown entry key.** A misspelt security key would still leave the agent unrestricted.
- **Open by default, closed per shape.** The next shape would be silent until someone remembered to close it.
- **Deep merge.** An entry holds alternatives (`command` or `url`) that a merge would combine into an invalid one.
- **Refuse a write that omits entries.** Every client would have to resend the section to change one entry.

## Project Compliance

`dev/PRODUCT.md` § Deciding rule 2 puts the security boundary and the operator's data before compatibility.
[ADR-054](054-model-first-delegation-and-one-authority-per-concern.md) requires one authority per concern, so the
checks individual parsers kept are deleted. [ADR-059](059-doctor-preserves-config-load-refusals.md) still governs how
`doctor` reports the refusal.
