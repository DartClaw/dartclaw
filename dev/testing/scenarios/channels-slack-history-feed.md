---
profile: channels
viewport: desktop
port: 3336
auth_token: devtoken0
---
# Scenario: Slack History Feed

Run this on a paired Slack workspace after `channels-slack-setup` once evidence is available to context research.

## Preparation

Owner: invite the bot to a test `#eng` channel. In the channels profile config, add its ID to `channels.slack.group_allowlist` with `agent: eng-bot` and `domains: [eng]`. Give the agent `context_research`, configure Claude as the default synthesis provider, enable `knowledge.inbox` and enable `channels.slack.history_feed` for the channel. Use a one-minute interval for both jobs. Restart the profile. Retain the data directory for the restart below.

## Steps

1. Owner: post a message with a distinct fact in `#eng` and reply to its thread. Copy both message links.
2. Runner: wait for the feed and inbox to fire. Read the inbox log for the Slack drop and check the two evidence records in the Knowledge Hub.
3. Owner: ask the bot a question in the channel that needs the distinct fact.
4. Runner: restart the profile and wait for another feed and inbox pass. Check the same records again.

## Expected

- The inbox reports two inserted records. Each record has the `eng` label, its own message URL, Slack author display name and message time. The feed and inbox start no model turn.
- The answer cites the fact’s message URL and author. The URL opens the original Slack message.
- After restart, the two evidence identities are still present exactly once.
