# agent-feed.nvim

A live panel of every Claude Code session on your machine and its subagents, for people who run several agents at once from [codecompanion.nvim](https://github.com/olimorris/codecompanion.nvim) chats, `claude` in tmux, or [hydra-acp](https://www.npmjs.com/package/@hydra-acp/cli).

![The agent feed panel](assets/panel.png)

- **State at a glance**: busy, idle, idle with a background task still running (and which), waiting for you (and on what), subagents running, done or stale. Finished work stays marked unread (`✦`) until you look at it.
- **Statusline counts** and `vim.notify` messages when a session starts waiting or finishes.
- **Jump**: `<CR>` goes to the session wherever it runs: a codecompanion chat in this nvim or another one (over RPC), or a `claude` tmux pane.
- **Resume**: closed sessions from the last 6 hours, and hydra sessions with no client attached, reopen in a codecompanion chat here or in a new tmux window. `:AgentResume` is a picker for the same list.
- **Context size**: each session shows how many tokens its context holds (`141k`), so you can tell whether to resume it or start fresh. `~` marks a session that was just compacted, where the size leaves out the system prompt and tools.
- **Local LLMs and other jobs**: anything that runs through `agent-job`, or writes a small JSON file, is listed with its model, run time and result.
- **Preview** the last few assistant messages, and **kill** a hydra session.

It reads the files Claude Code already writes under `~/.claude`, or each folder in `accounts` (`sessions/<pid>.json` and project transcripts), so it needs no hooks or daemon. It polls every 2 seconds and does the heavier transcript scans only while the panel is open.

Linux-oriented: process lookups read `/proc`. Run `:checkhealth agent_feed` to see what is available.

## Requirements

- Neovim 0.11+
- Claude Code
- Optional: codecompanion.nvim with the `claude_code` ACP adapter (to open sessions in chats), tmux, hydra-acp

## Install (lazy.nvim)

```lua
{
    "zhliau/agent-feed.nvim",
    opts = {},
}
```

### Sessions that outlive nvim

`require("agent_feed.adapters").claude_hydra()` builds codecompanion's `claude_code` adapter launched through `hydra-acp`, so the session keeps running when nvim quits. The feed reopens hydra sessions through it.

```lua
require("codecompanion").setup({
    adapters = {
        acp = {
            claude_hydra = function()
                -- agent = the agent name in ~/.hydra-acp/config.json; extend is merged over the adapter
                return require("agent_feed.adapters").claude_hydra({ agent = "claude" })
            end,
        },
    },
})
```

### Statusline

`require("agent_feed").statusline()` returns the counts (`✦` finished and unread, `!` waiting for you, `●` busy, `▶` subagents running), and `statusline_color()` returns a highlight group name. For lualine:

```lua
{
    function() return require("agent_feed").statusline() end,
    color = function() return require("agent_feed").statusline_color() end,
    on_click = function() require("agent_feed").toggle() end,
}
```

## Configuration

Defaults:

```lua
require("agent_feed").setup({
    -- one entry per Claude config folder; see "Several accounts"
    accounts = {
        { name = "claude", dir = "~/.claude", adapters = { claude = "claude_code", hydra = "claude_hydra" } },
    },
    jobs_dir = "~/.local/state/agent-feed/jobs",
    poll_ms = 2000,
    -- kill a chat's hydra session when the chat is closed (<C-c>); quitting nvim leaves it running
    kill_hydra_on_close = true,
    -- false skips a mapping
    keymaps = { toggle = "<Leader>aa", mark_all_read = "<Leader>ar", resume = "<Leader>as" },
})
```

### Several accounts

If you run a second Claude account with its own `CLAUDE_CONFIG_DIR`, list both folders. Rows then show the account's name.

```lua
accounts = {
    { name = "home", dir = "~/.claude", adapters = { claude = "claude_code", hydra = "claude_hydra" } },
    { name = "work", dir = "~/.claude-work", adapters = { hydra = "claude_work_hydra" } },
},
```

`adapters` are the codecompanion adapters that reopen the account's sessions in a chat: `hydra` for sessions hydra-acp knows, `claude` for the rest. Leave one out if the account doesn't have it. The feed never falls back to another account's adapter; `t` still opens the session in tmux with the right folder.

`accounts` replaces the earlier `claude_dir` and `adapters` options, which are no longer read.

## Panel keys

`:AgentFeed` toggles the panel. In it, `?` shows this list:

| Key | Action |
| --- | --- |
| `<CR>` | Jump to the session (a subagent jumps to its parent, a job shows its output); open a closed or unattached one in a chat here |
| `t` | Open a closed or hydra session in a new tmux window |
| `x` | Kill a hydra session (it stays resumable; an attached chat stays open with a "Session stopped" marker) |
| `K` | Preview recent output |
| `r` / `R` | Mark this row / everything read |
| `q` | Close |

Highlight groups are all `AgentFeed*` and link to standard groups with `default = true`, so a colorscheme or `:hi` wins.

## Jobs

Work that isn't a Claude Code session, such as a local LLM run, shows up under "Jobs" while it runs and for 2 hours after. Put `bin/agent-job` on your `PATH` and start the command through it:

```sh
agent-job -t "Tidy the parser" -m qwen4-35b -- opencode run "tidy up src/parser.lua"
```

It passes output, signals and the exit code through, and saves the output for `K`. A runner that already writes a log can name it with `-l`; a `.jsonl` log is read as Claude Code `stream-json`.

A tool can also write the file itself, as `<jobs_dir>/<any id>.json`. Replace it in one step (write a temporary file, then rename):

| Field | | |
| --- | --- | --- |
| `title` | required | What the job is doing |
| `pid` | required | A process that lives as long as the job. If it's gone without `finished_at`, the job shows as stale |
| `started_at` | | Unix seconds |
| `finished_at`, `exit_code` | | Written when it ends. A non-zero `exit_code` shows as failed |
| `runner`, `model`, `cwd` | | Shown beside the title |
| `log` | | Path that `K` previews |

## How "waiting" stays accurate

Claude Code marks an SDK session as waiting on a "permission prompt" whenever it asks the client about a tool, including tools codecompanion approves by itself. The plugin records on each chat buffer whether codecompanion is really showing an approval (`b:cc_approval_pending`), and the feed asks every nvim for it, so those sessions show as busy instead.

## License

MIT
