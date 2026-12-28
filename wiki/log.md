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
