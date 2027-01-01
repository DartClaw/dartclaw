# Troubleshooting

Common issues when running DartClaw as a personal assistant or automation platform. Check these before diving into logs.

## Scheduled Jobs

### Job not firing

1. **Is the server running?** Cron jobs only fire when `dartclaw serve` is active
2. **Check timezone**: Cron expressions use server-local time. Run `date` on your server to confirm. If your server is UTC but you want 7 AM Berlin time, use `0 5 * * *` in winter (UTC+1) or `0 4 * * *` in summer (UTC+2)
3. **Check syntax**: Cron uses 5-field format: `minute hour day-of-month month day-of-week`. Common mistake: `7 0 * * *` fires at 12:07 AM, not 7:00 AM (should be `0 7 * * *`)
4. **Enable verbose logging**: Set `logging.level: FINE` and look for `Scheduling` or `CronScheduler` entries
5. **Test with interval**: Replace your cron expression with a short interval to verify the job runs:
   ```yaml
   schedule:
     type: interval
     minutes: 1
   ```

### Job fires but produces no output

1. **Check `delivery` mode**: `delivery: none` means output goes to logs only, not to any session or channel
2. **Check the prompt**: If your prompt says "skip if empty" and its memory search plus input files such as `errors.md` return nothing, the agent may do nothing. Check the cron session in the web UI sidebar
3. **Model availability**: If the configured model is unavailable or the API key is invalid, the turn will fail silently. Check logs for API errors

### Job fires but `announce` doesn't reach my phone

`announce` notifies every open web page and messages the active DM conversations on registered channels. When nobody is there, the run reads **not delivered** in Runs with **Show background runs** on, and its row opens the result.

1. **Is a channel connected?** `announce` reaches a phone only through a DM conversation that is already active. Check `/settings` in the web UI for channel connection status
2. **Check channel health**: WhatsApp requires the GOWA sidecar to be running and paired. Signal requires `signal-cli` to be running and an account to be linked. Google Chat uses webhooks (no sidecar)
3. **Check logs**: Look for "announce" or "delivery" in the logs to see where the result was routed

## Memory

### A personal-memory curation request is rejected

1. Read the current collection revision and target entry revisions with `memory_read` or `memory_search`.
2. Retry `memory_apply` with those revisions and a wholly valid operation set. One malformed, overlapping, missing, or stale target rejects the entire set.
3. If the rejection says an ID "was not included in the bounded snapshot", the call came from a `memory-curation` run, which may only change the entries its own snapshot showed it. Wait for the next run, whose snapshot is composed fresh, or apply the change yourself outside the run.
4. If canonical commit succeeded but the index is degraded, keep the returned collection revision and run index recovery or `dartclaw rebuild-index` rather than replaying the mutation.

### Memory search returns nothing

1. **Has the search index been built?** Stop DartClaw and run `dartclaw rebuild-index` to rebuild PostgreSQL lexical projections
2. **Are entries being saved?** Use `memory_search` and `memory_read`, or inspect the Memory dashboard at `/memory`, to confirm the expected canonical entries exist
3. **Search backend**: lexical mode uses language-aware token/stem matching. For semantic retrieval, explicitly enable
   `search.backend: hybrid`, pgvector, and an embedding provider

## Git Sync

### Git sync not committing

1. **Is git sync enabled?**
   ```yaml
   workspace:
     git_sync:
       enabled: true
   ```
2. **Is the workspace a git repo?** Run `ls -la <data_dir>/workspace/.git` to check. If not: `cd <data_dir>/workspace && git init`
3. **Has the git-sync interval elapsed?** Git sync runs on its own `workspace.git_sync.interval_minutes` schedule (default 30), independent of the heartbeat
4. **Are there changes to commit?** Git sync only commits when workspace files change. If nothing changed since the last sync, no commit is created

### Git push failing

1. **Is a remote configured?** Run `cd <data_dir>/workspace && git remote -v`. If empty: `git remote add origin <url>`
2. **Is `push_enabled` set?**
   ```yaml
   workspace:
     git_sync:
       push_enabled: true
   ```
3. **Authentication**: SSH keys or credential helpers must be configured for the git user running `dartclaw`. Test with `cd <data_dir>/workspace && git push --dry-run origin HEAD` manually
4. **Does the remote already have commits?** A repository created with a README rejects the first push to that branch. Use an empty one, or merge its branch into the workspace first

## Channels

### WhatsApp messages not reaching DartClaw

1. **Is GOWA running?** The WhatsApp sidecar must be running and paired. Check `/settings` in the web UI
2. **Is the sender allowlisted?** If `dm_access: allowlist`, the sender's JID must be in `dm_allowlist`. JID format: international phone number + `@s.whatsapp.net` (e.g., `+49 123 456 7890` → `491234567890@s.whatsapp.net`)
3. **Is the sender paired?** If `dm_access: pairing`, the sender must be approved at `/settings/channels/whatsapp`. Choose **Approve with development access** there, or bind a restricted agent on the row; otherwise the contact cannot chat
4. **A guard blocking?** A tool call the turn made may have been refused by the command, file, network, or content guard. Check the guard audit log at `/health-dashboard`

### Google Chat bot not responding

1. **Is the webhook URL correct?** The Google Chat app must be configured to send events to `https://<your-host>/integrations/googlechat` (or your custom `channels.google_chat.webhook_path`)
2. **Is JWT verification passing?** The guard audit log at `/health-dashboard` shows `invalid_google_chat_jwt` under guard `FailedAuth` when it is not; set `logging.level: FINE` to log the cause. The `service_account` must match the GCP project
3. **Is the sender allowlisted?** Check `dm_access` and `dm_allowlist` settings

## General

### Server won't start

1. **Port conflict**: Another process may be using the configured port. Check with `lsof -i :<port>`
2. **Invalid config**: Run `dartclaw --config <path> serve` and check for YAML parsing errors in the output
3. **Missing data directory**: The `data_dir` must exist or be creatable. Check permissions

### High API costs

1. **Check cron frequency**: A 5-minute interval job makes ~288 API calls/day. Consider whether you need that frequency
2. **Use a cheaper global model**: Set `agent.model: haiku` to reduce costs across all turns (cron, heartbeat, and chat share the same model). Use per-task `configJson.model` overrides for work that needs a more capable model
3. **Check `max_turns`**: High `max_turns` values allow the agent to use more tool calls per session. Lower values cap API usage per job. Only Claude enforces the limit; Codex and ACP agents ignore it
4. **Review heartbeat interval**: A 30-minute heartbeat with an active HEARTBEAT.md checklist also consumes tokens. Consider 60 or 120 minutes if your checklist is simple
5. **Monitor usage**: Run `dartclaw metrics` for tokens per task, workflow run and prompt-job fire, and set `governance.budget.daily_tokens` to limit a day

### How do I know my assistant is working?

See [Monitoring Your Assistant](_common-patterns.md#monitoring-your-assistant).
