---
title: Overview
type: overview
tags: [architecture, accounts]
created: 2026-12-28
updated: 2026-12-28
related_files: [lua/agent_feed/config.lua, lua/agent_feed/init.lua]
---

# Overview

The feed polls files that Claude Code writes in its config folder. It needs no hooks or daemon.

## Accounts

`accounts` (`lua/agent_feed/config.lua`) lists one entry per Claude config folder. Every session and closed row
carries its entry in `.account`, and anything that depends on the account reads it from there:

- which folder its transcript and subagents are in
- which codecompanion adapter reopens it (`chat_target`)
- the `CLAUDE_CONFIG_DIR` for `claude` in tmux (`claude_cmd`)

Key decisions:

- **No fallback between accounts.** Another account's adapter wouldn't find the session, so a missing adapter is a
  warning.
- **`~/.claude` is opened with `CLAUDE_CONFIG_DIR` cleared, not set.** When it is set, Claude Code looks for
  `.claude.json` inside the folder instead of in `~`.
- **hydra-acp's session list already covers every account**, so it is read once.
- **A session id found in two accounts belongs to the first**, which covers copied or symlinked folders.
