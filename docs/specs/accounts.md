# Several Claude accounts in one feed

## Problem

Claude Code keeps everything in one config folder, `~/.claude` unless `CLAUDE_CONFIG_DIR` says otherwise. People
with two accounts run the second one with its own folder. The feed reads exactly one folder (`claude_dir`), so:

1. Sessions, subagents and closed sessions of the second account never appear, and never count or notify.
2. `kill_hydra_on_close` compares the chat's adapter with the single `adapters.hydra`, so closing a chat of the
   second account leaves its hydra session running.
3. Listing the second folder without more changes would reopen its sessions under the first account.

## Design

One option, `accounts`, replaces both `claude_dir` and `adapters`. There is no fallback for the old names.

```lua
accounts = {
    { name = "claude", dir = "~/.claude", adapters = { claude = "claude_code", hydra = "claude_hydra" } },
},
```

- `name` (required): the tag shown on rows when there is more than one account.
- `dir` (required): the Claude config folder.
- `adapters.hydra`: the codecompanion adapter that reopens sessions the hydra-acp daemon knows.
- `adapters.claude`: the adapter for the rest. Either may be left out when the account has no such adapter.

Every session and closed entry carries its account in `.account` (the table from the options, with `dir`
expanded). Everything that depends on the account reads it from there. hydra's own list already covers all
accounts, so `refresh_hydra` doesn't change.

A user's `accounts` list replaces the default list. `vim.tbl_deep_extend` already does that for lists.

General rules: Lua only, no new dependencies, no compatibility code for `claude_dir`/`adapters`, no changes to
code the task doesn't name. Match the existing style (4 spaces, double quotes, comments only for the "why").

## Task 1: Read every account

Files: `lua/agent_feed/config.lua`, `lua/agent_feed/init.lua`, `lua/agent_feed/health.lua`

`config.lua`
- In `M.defaults`, replace `claude_dir` and `adapters` with `accounts` as shown above, with a short comment.
- In `M.set`, after merging, check every account: `name` and `dir` must be non-empty strings, otherwise
  `error()` with a message that names the entry's index and the missing field. An empty `accounts` list is an
  error too. Set `dir = vim.fn.expand(dir)` and default `adapters` to `{}`.
- Don't modify the caller's table or `M.defaults`: work on the merged copy, and `vim.deepcopy` the accounts list
  first, because `tbl_deep_extend` keeps references to list values.

`init.lua`
- Remove `CLAUDE_DIR` and its assignment in `M.setup`. Use `config.options.accounts`.
- `scan`: loop over the accounts and glob `<dir>/sessions/*.json` in each. Set `s.account` before calling
  `live_details`, which needs it. The subagent glob uses `s.account.dir`.
- `session_transcript`: glob under `s.account.dir`.
- `refresh_closed`: loop over the accounts and set `account` on each entry. The 6 hour limit, the newest-first
  sort and `CLOSED_MAX` apply to the combined list.
- `render`: when there is more than one account, session rows and closed rows show the account name in an
  `AgentFeedDim` column directly before the folder, padded to the longest account name plus a space. With one
  account the rows stay exactly as they are now.
- `chat_target` and `kill_hydra_on_close` still have to work after `config.options.adapters` is gone. Task 2 does
  them properly; in this task read `config.options.accounts[1].adapters` in both.

`health.lua`
- Do the session folder check once per account, with the account name in the message.

Edge cases:
- An account folder, or its `sessions` or `projects` folder, doesn't exist: no rows from it, no error, and the
  other accounts still show.
- The same `sessionId` turns up in two accounts (a copied or symlinked folder): list it once, first account wins,
  in both `scan` and `refresh_closed`. A session live in one account isn't listed as closed from another.
- A session file that is empty or half written is skipped, as now.

Security: folders come from the user's own config. Don't log or display file contents beyond what is shown now.

Tests: none in this task.

Verify: `nvim --clean --headless --cmd "set rtp^=." -c "lua require('agent_feed').setup({}); vim.cmd('AgentFeed')" -c "qa!"`
must print nothing.

## Task 2: Reopen and kill in the right account

Files: `lua/agent_feed/init.lua`, `tests/accounts.lua` (new)

`init.lua`
- `chat_target` takes the account as well: `chat_target(account, claude_session_id, title, cwd)`. It picks
  `account.adapters.hydra` if hydra knows the session, otherwise `account.adapters.claude`. If that adapter isn't
  configured, it shows a `vim.notify` warning naming the account and the missing key, and returns nil.
  Never use another account's adapter instead.
- Update all callers: `resume_in_chat`, `jump`, and `M.resume_picker` (its live items need the session's account).
  When `chat_target` returns nil, stop: don't open a chat, and in `resume_in_chat` don't call `forget_closed`, so
  the row stays.
- Add `claude_cmd(account, args)`, which returns the command list for running `claude` in a tmux window:
  - for `~/.claude`: `{ "env", "-u", "CLAUDE_CONFIG_DIR", "claude", ... }`
  - for any other folder: `{ "env", "CLAUDE_CONFIG_DIR=<dir>", "claude", ... }`

  Comment why: the tmux server may have the variable set from another account, and setting it to `~/.claude`
  isn't the same as leaving it unset, since Claude Code then looks for `.claude.json` inside the folder. Compare
  with `vim.fn.expand("~/.claude")`, ignoring a trailing slash.
- Use it in `resume_in_tmux` (`--resume <id>`) and in `jump` for `bg` sessions (`attach <id>`). The
  `hydra-acp --session` commands don't change, since the daemon knows each session's agent.
- `kill_hydra_on_close`: act when the chat's adapter name is the `adapters.hydra` of any account.

Edge cases:
- Account without `adapters.claude`, closed session unknown to hydra: warning, row stays, `t` still works.
- Account folder containing spaces: commands stay argument lists, never a joined shell string.
- Chat closed while another client is attached: the session keeps running, as now.

Security: pass the folder and session id as separate arguments; never build a shell command by concatenation.

Tests: `tests/accounts.lua`, run with `nvim -l`. It prints one `ok <name>` line per test, and exits non-zero on the
first failure. Set up before requiring the plugin:
- `vim.opt.rtp:prepend(vim.fn.getcwd())`, and `XDG_RUNTIME_DIR` pointing to an empty temporary folder so no
  running nvim is contacted.
- Two temporary account folders, "one" and "two", the second with a space in its path. Each has one live session
  file (with this nvim's own pid, so it counts as alive) and one closed transcript under `projects/p/` holding an
  `ai-title` record and a `cwd`. "two" also has a second closed transcript that hydra knows.
- A temporary `PATH` folder in front with executable fakes: `hydra-acp` prints a JSON list with that one session
  (`sessionId`, `upstreamSessionId`, `status`, `attachedClients`), and `tmux` appends its arguments to a file, one
  per line. Set `TMUX` to any value.
- `package.loaded["codecompanion.interactions.chat"]` is a stub: `buf_get_chat` returns `{}`, and `new` records
  `opts.adapter` and returns nil.
- Open the panel with `toggle()`, wait with `vim.wait` for rows, put the cursor on a row, and call the mapping's
  callback from `vim.fn.maparg(key, "n", false, true)`.

Exactly these tests:
1. Live and closed sessions of both accounts are listed, each with its account name.
2. `<CR>` on the closed session of "two" that hydra knows opens the hydra adapter of "two".
3. `<CR>` on the closed session of "two" that hydra doesn't know, with no `adapters.claude`, opens nothing and
   keeps the row.
4. `t` on that same row runs `claude --resume` with `CLAUDE_CONFIG_DIR=<folder of two>` as one argument.

Verify: `nvim --clean --headless -l tests/accounts.lua`

## Task 3: Live config, README and wiki

- `~/.config/nvim/lua/plugins/agent-feed.lua`: list the personal account and the work account. The work account
  has only `adapters.hydra` (`claude_code_work`), because it has no adapter that skips hydra.
- `README.md`: replace `claude_dir` and `adapters` in the configuration block, add a short "Several accounts"
  section with a two-account example, and mention the breaking change.
- `wiki/`: the repo has none yet. Create `index.md`, `overview.md`, `log.md` and `schema.md`, covering only accounts.
- This repo is public: use "work" as the example name, never a real employer or folder name.

Verify: restart nvim, open the panel, and compare its rows with the files in both `sessions` folders. Then close
a work chat that has nothing running and check with `hydra-acp session --all --json` that its session goes cold.

## Out of scope

- Sessions of `qwen-impl` runs (`~/.claude-local`), which are already listed under Jobs.
- Closed sessions without an AI title, and the 6 hour and 8 row limits.
