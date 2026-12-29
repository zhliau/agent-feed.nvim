---
title: Log
type: overview
tags: [log]
created: 2026-12-28
updated: 2026-12-28
related_files: []
---

# Log

## 2026-12-28: several accounts

- **What:** `accounts` replaces `claude_dir` and `adapters`. Files: `lua/agent_feed/{config,init,health}.lua`,
  `tests/accounts.lua`.
- **Why:** the feed read one config folder, so a second account's sessions never appeared. Closing one of its chats
  also left the hydra session running, because only one hydra adapter name was recognised.

## 2026-12-28: idle compactions no longer block a hydra session

- **What:** `bin/acp-async-tasks` adds `_meta.claudeCode.toolName` and `rawOutput` to compaction reports. Test:
  `tests/acp_async_tasks.py`.
- **Why:** announcing the `asyncTasks` capability makes claude-agent-acp treat the client as JetBrains AIR, and it then leaves
  those fields out. hydra ends an idle compaction's turn on `rawOutput.trigger == "idle"`, so the turn never ended and
  hydra held every later prompt until a cancel (up to 5 hours). Seen with claude-agent-acp 0.115.0 and hydra-acp 0.1.235.
