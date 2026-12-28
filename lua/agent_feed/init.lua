-- Live feed of Claude Code sessions and their subagents.
-- Claude Code keeps one ~/.claude/sessions/<pid>.json per running session with a
-- busy/idle/waiting status, and writes each subagent to
-- ~/.claude/projects/<project>/<sessionId>/subagents/agent-<id>.{jsonl,meta.json}.
local config = require("agent_feed.config")
local jobs = require("agent_feed.jobs")

local M = {}

local uv = vim.uv or vim.loop
-- A subagent whose transcript hasn't moved in this long is assumed abandoned.
local STALE_SECS = 15 * 60
local SHOW_DONE_SECS = 2 * 60 * 60
-- A finished session or subagent stays marked new until previewed, jumped to, or this old.
local NEW_SECS = 30 * 60
local CLOSED_SECS = 6 * 60 * 60
local CLOSED_MAX = 8
-- Globbing every transcript is the heaviest read here, so it runs only while the panel is open and not every poll.
local CLOSED_REFRESH_SECS = 15

local label, title, refresh_titles, needs_check, reconcile_waiting, record_focus, focused_session

local state = { sessions = {}, subagents = {}, jobs = {}, closed = {}, seen = {}, unseen = {}, first_scan = true, focus = nil }
local panel = { buf = nil, win = nil, lines_meta = {} }

local function read_file(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local s = f:read("*a")
    f:close()
    return s
end

local function decode(s)
    local ok, v = pcall(vim.json.decode, s, { luanil = { object = true, array = true } })
    return ok and v or nil
end

local function tail_lines(path, bytes)
    local f = io.open(path, "r")
    if not f then
        return {}
    end
    local size = f:seek("end")
    f:seek("set", math.max(0, size - bytes))
    local chunk = f:read("*a") or ""
    f:close()
    local lines = vim.split(chunk, "\n", { trimempty = true })
    if size > bytes then
        table.remove(lines, 1)
    end
    return lines
end

local function pid_alive(pid)
    return pid and uv.kill(pid, 0) == 0
end

local function subagent_state(jsonl, mtime)
    local lines = tail_lines(jsonl, 16384)
    local last = lines[#lines] and decode(lines[#lines])
    if last and last.type == "assistant" and last.message and last.message.stop_reason == "end_turn" then
        return "done"
    end
    if os.time() - mtime > STALE_SECS then
        return "stale"
    end
    return "running"
end

local function fit(text, width)
    return vim.fn.strchars(text) > width and (vim.fn.strcharpart(text, 0, width - 1) .. "…") or text
end

-- Skill-run subagents (e.g. /code-review) skip the Agent tool, so their meta has no description;
-- the first line of their prompt is the next best label. Cached because the prompt never changes.
local prompt_labels = {}

local function prompt_label(jsonl)
    if prompt_labels[jsonl] == nil then
        local f = io.open(jsonl, "r")
        local rec = f and decode(f:read("l") or "")
        if f then
            f:close()
        end
        local content = rec and rec.message and rec.message.content
        if type(content) == "table" then
            content = content[1] and content[1].text
        end
        local first = type(content) == "string" and content:match("^%s*([^\n]+)")
        prompt_labels[jsonl] = first and fit((first:gsub("`", "")), 60) or false
    end
    return prompt_labels[jsonl] or nil
end

-- The context the newest of these transcript lines leaves behind, e.g. "141k", or nil when none of them says.
-- A reply's usage covers everything sent plus the reply. Compaction reports only what it kept, without the
-- system prompt and tools, so that size is marked approximate until the next reply.
local function context_size(lines)
    for i = #lines, 1, -1 do
        local line = lines[i]
        local tokens, prefix
        if line:find('"subtype":"compact_boundary"', 1, true) then
            local rec = decode(line)
            if rec and rec.subtype == "compact_boundary" then
                tokens, prefix = rec.compactMetadata and rec.compactMetadata.postTokens, "~"
                if not tokens then
                    return "?"
                end
            end
        elseif line:find('"type":"assistant"', 1, true) and line:find('"usage":{', 1, true) then
            local rec = decode(line)
            local usage = rec and rec.type == "assistant" and rec.message and rec.message.usage
            if usage then
                tokens = (usage.input_tokens or 0)
                    + (usage.cache_creation_input_tokens or 0)
                    + (usage.cache_read_input_tokens or 0)
                    + (usage.output_tokens or 0)
            end
        end
        -- Messages Claude Code writes itself, such as API errors, report zero usage
        if tokens and tokens > 0 then
            local size = tokens < 999500 and ("%dk"):format(math.max(1, math.floor(tokens / 1000 + 0.5)))
                or ("%.1fM"):format(tokens / 1e6)
            return (prefix or "") .. size
        end
    end
    return nil
end

local transcripts = {}

local function session_transcript(s)
    transcripts[s.sessionId] = transcripts[s.sessionId]
        or vim.fn.glob(s.account.dir .. "/projects/*/" .. s.sessionId .. ".jsonl", false, true)[1]
    return transcripts[s.sessionId]
end

-- What the call that started a background task says it does. The call is normally among these lines; one that
-- ran a while before moving to the background is further up the transcript.
local function task_name(path, lines, call_id)
    for _, source in ipairs({ lines, tail_lines(path, 1048576) }) do
        for i = #source, 1, -1 do
            if source[i]:find('"type":"tool_use","id":"' .. call_id, 1, true) then
                local rec = decode(source[i])
                for _, part in ipairs(rec and rec.message and rec.message.content or {}) do
                    if part.id == call_id and part.input then
                        return part.input.description or part.input.command
                    end
                end
            end
        end
    end
    return nil
end

-- Keeps tasks (id -> { name, started }) up to date with the background commands and monitors these lines start
-- and end. Background subagents aren't included, as they have transcripts of their own.
local function track_tasks(tasks, path, lines)
    for _, line in ipairs(lines) do
        if line:find('"type":"queue-operation"', 1, true) and line:find("<task-notification>", 1, true) then
            -- A monitor also notifies for each event; only a notification with a status is the end
            local rec = decode(line)
            local content = rec and type(rec.content) == "string" and rec.content or ""
            for note in content:gmatch("<task%-notification>(.-)</task%-notification>") do
                local id = note:match("<task%-id>([^<]+)</task%-id>")
                if id and note:find("<status>", 1, true) then
                    tasks[id] = nil
                end
            end
        elseif line:find('"toolUseResult":{', 1, true)
            and (line:find('"backgroundTaskId"', 1, true) or line:find('"taskId"', 1, true) or line:find('"task_id"', 1, true)) then
            local rec = decode(line)
            local result = rec and rec.toolUseResult
            if type(result) == "table" then
                -- Monitor's result has a timeout, which tells it apart from the to-do list tools' taskId
                local id = result.backgroundTaskId or (result.timeoutMs and result.taskId)
                if id then
                    local content = rec.message and rec.message.content
                    local call_id = type(content) == "table" and content[1] and content[1].tool_use_id
                    local name = call_id and task_name(path, lines, call_id) or "background task"
                    tasks[id] = { name = (vim.trim(name):gsub("%s+", " ")), started = rec.timestamp or "" }
                elseif result.task_id and result.task_type then
                    -- TaskStop, which sends no notification
                    tasks[result.task_id] = nil
                end
            end
        end
    end
end

-- Claude Code appends an ai-title record whenever it retitles a session, so the latest one wins. The context
-- size and background tasks are read along with it.
-- Only bytes added since the last poll are read; the first read covers the whole transcript once.
local live_info = {}

local function live_details(s)
    local path = session_transcript(s)
    if not path then
        return {}
    end
    local entry = live_info[s.sessionId] or { offset = 0, tasks = {} }
    live_info[s.sessionId] = entry
    local f = io.open(path, "r")
    if not f then
        return entry
    end
    f:seek("set", entry.offset)
    local chunk = f:read("*a") or ""
    f:close()
    local complete = chunk:match(".*()\n")
    if complete then
        entry.offset = entry.offset + complete
        local lines = vim.split(chunk:sub(1, complete), "\n", { trimempty = true })
        for _, line in ipairs(lines) do
            if line:find('"type":"ai-title"', 1, true) then
                local rec = decode(line)
                entry.title = rec and rec.aiTitle or entry.title
            end
        end
        entry.context = context_size(lines) or entry.context
        track_tasks(entry.tasks, path, lines)
    end
    return entry
end

-- Names of the background tasks a session is running, oldest first
local function running_tasks(s, tasks)
    -- Tasks die with the process that started them, without a record of it
    local since = os.date("!%Y-%m-%dT%H:%M:%S", math.floor((s.startedAt or 0) / 1000))
    local running = vim.tbl_filter(function(task)
        return task.started >= since
    end, vim.tbl_values(tasks or {}))
    table.sort(running, function(a, b)
        return a.started < b.started
    end)
    return vim.tbl_map(function(task)
        return task.name
    end, running)
end

local function scan()
    local sessions, subagents = {}, {}
    -- A copied or symlinked folder repeats sessions; the first account keeps them
    local owner = {}
    for _, account in ipairs(config.options.accounts) do
        for _, path in ipairs(vim.fn.glob(account.dir .. "/sessions/*.json", false, true)) do
            local s = decode(read_file(path) or "")
            if s and s.sessionId and pid_alive(s.pid) and (owner[s.sessionId] or account) == account then
                owner[s.sessionId] = account
                s.account = account
                local info = live_details(s)
                s.ai_title, s.context = info.title, info.context
                s.tasks = running_tasks(s, info.tasks)
                table.insert(sessions, s)
            end
        end
    end
    table.sort(sessions, function(a, b)
        return (a.name or "") < (b.name or "")
    end)

    local now = os.time()
    for _, s in ipairs(sessions) do
        local dirs = vim.fn.glob(s.account.dir .. "/projects/*/" .. s.sessionId .. "/subagents", false, true)
        for _, dir in ipairs(dirs) do
            for _, jsonl in ipairs(vim.fn.glob(dir .. "/agent-*.jsonl", false, true)) do
                local stat = uv.fs_stat(jsonl)
                local mtime = stat and stat.mtime.sec or 0
                local meta = decode(read_file(jsonl:gsub("%.jsonl$", ".meta.json")) or "") or {}
                local st = subagent_state(jsonl, mtime)
                if st == "running" then
                    table.insert(s.tasks, meta.description or prompt_label(jsonl) or "subagent")
                end
                if st == "running" or now - mtime < SHOW_DONE_SECS then
                    table.insert(subagents, {
                        id = jsonl:match("agent%-(%w+)%.jsonl$"),
                        path = jsonl,
                        session = s,
                        description = meta.description or prompt_label(jsonl) or "(no description)",
                        agent_type = meta.agentType or "agent",
                        state = st,
                        mtime = mtime,
                    })
                end
            end
        end
    end
    table.sort(subagents, function(a, b)
        return a.mtime > b.mtime
    end)
    -- Claude Code calls a session idle once its turn ends, even with work still going in the background
    for _, s in ipairs(sessions) do
        if s.status == "idle" and #s.tasks > 0 then
            s.status = "running"
        end
    end
    return sessions, subagents
end

-- ai-title records are appended every few turns, so the tail almost always has the latest one. Claude Code
-- repeats the first title rather than retitling, so a long chat that changed topic keeps its opening title;
-- the last-prompt record shows where it ended. Transcripts without a title are headless runs (scheduled jobs,
-- `claude -p`), not chats worth resuming.
local transcript_info = {}

local function closed_details(path, mtime)
    local cached = transcript_info[path]
    if cached and cached.mtime == mtime then
        return cached
    end
    local lines = tail_lines(path, 524288)
    local info = { mtime = mtime, context = context_size(lines) }
    for i = #lines, 1, -1 do
        if not info.title and lines[i]:find('"type":"ai-title"', 1, true) then
            local rec = decode(lines[i])
            info.title = rec and rec.aiTitle
        end
        if not info.last_prompt and lines[i]:find('"type":"last-prompt"', 1, true) then
            local rec = decode(lines[i])
            local first = rec and type(rec.lastPrompt) == "string" and rec.lastPrompt:match("^%s*([^\n]+)")
            info.last_prompt = first and vim.trim(first) or false
        end
        info.cwd = info.cwd or lines[i]:match('"cwd":"([^"]*)"')
        if info.title and info.cwd and info.last_prompt ~= nil then
            break
        end
    end
    transcript_info[path] = info
    return info
end

-- hydra-acp sessions keyed by Claude's session id (upstreamSessionId), refreshed in the background.
local hydra = { by_upstream = {}, at = 0, inflight = false }
local HYDRA_REFRESH_SECS = 10

local function refresh_hydra(force, done)
    if hydra.inflight or vim.fn.executable("hydra-acp") == 0 or (not force and os.time() - hydra.at < HYDRA_REFRESH_SECS) then
        return done and done()
    end
    hydra.inflight = true
    local ok = pcall(vim.system, { "timeout", "5", "hydra-acp", "session", "--all", "--json" }, { text = true }, function(res)
        vim.schedule(function()
            hydra.inflight, hydra.at = false, os.time()
            local list = res.code == 0 and decode(res.stdout or "") or nil
            if type(list) == "table" then
                local by = {}
                for _, h in ipairs(list) do
                    if h.upstreamSessionId then
                        by[h.upstreamSessionId] = h
                    end
                end
                hydra.by_upstream = by
            end
            if done then
                done()
            end
        end)
    end)
    if not ok then
        hydra.inflight = false
        return done and done()
    end
end

-- A resume may continue under a new sessionId, which would leave the old transcript listed here.
local resumed = {}
local closed_at = 0

local function refresh_closed(force)
    if not force and os.time() - closed_at < CLOSED_REFRESH_SECS then
        return
    end
    closed_at = os.time()
    local live = {}
    for _, s in ipairs(state.sessions) do
        live[s.sessionId] = true
    end
    local now, closed, owner = os.time(), {}, {}
    for _, account in ipairs(config.options.accounts) do
        for _, path in ipairs(vim.fn.glob(account.dir .. "/projects/*/*.jsonl", false, true)) do
            local id = path:match("([%w-]+)%.jsonl$")
            local stat = uv.fs_stat(path)
            local mtime = stat and stat.mtime.sec or 0
            if id and not live[id] and not resumed[id] and now - mtime < CLOSED_SECS and (owner[id] or account) == account then
                owner[id] = account
                local info = closed_details(path, mtime)
                if info.title then
                    table.insert(closed, { sessionId = id, account = account, path = path, cwd = info.cwd, title = info.title, last_prompt = info.last_prompt or nil, context = info.context, mtime = mtime })
                end
            end
        end
    end
    table.sort(closed, function(a, b)
        return a.mtime > b.mtime
    end)
    state.closed = vim.list_slice(closed, 1, CLOSED_MAX)
end

local function notify_changes(sessions, subagents)
    if state.first_scan then
        return
    end
    for _, j in ipairs(state.jobs) do
        if state.seen["j:" .. j.id] == "running" and j.state ~= "running" then
            local level = j.state == "done" and vim.log.levels.INFO or vim.log.levels.WARN
            vim.notify(("%s %s: %s"):format(j.runner, j.state, j.title), level, { title = "Agents" })
            state.unseen["j:" .. j.id] = os.time()
        end
    end
    for _, s in ipairs(sessions) do
        local key = "s:" .. s.sessionId
        if s.status == "waiting" and state.seen[key] ~= "waiting" then
            vim.notify(("%s is waiting: %s"):format(label(s), s.waitingFor or "input"), vim.log.levels.WARN, { title = "Agents" })
        end
        local turn_over = s.status == "idle" or s.status == "running"
        if turn_over and state.seen[key] == "busy" then
            local still = s.tasks[1] and (", still running: " .. s.tasks[1]) or ""
            vim.notify(("%s finished%s"):format(label(s), still), vim.log.levels.INFO, { title = "Agents" })
            state.unseen[key] = os.time()
        elseif not turn_over then
            state.unseen[key] = nil
        end
    end
    for _, a in ipairs(subagents) do
        local key = "a:" .. a.id
        if state.seen[key] == "running" and a.state ~= "running" then
            local level = a.state == "done" and vim.log.levels.INFO or vim.log.levels.WARN
            vim.notify(("Subagent %s: %s (%s)"):format(a.state, a.description, label(a.session)), level, { title = "Agents" })
            state.unseen[a.id] = os.time()
        end
    end
end

local function remember(sessions, subagents)
    state.seen = {}
    for _, s in ipairs(sessions) do
        state.seen["s:" .. s.sessionId] = s.status
    end
    for _, a in ipairs(subagents) do
        state.seen["a:" .. a.id] = a.state
    end
    for _, j in ipairs(state.jobs) do
        state.seen["j:" .. j.id] = j.state
    end
end

local function counts()
    local c = { busy = 0, waiting = 0, running = 0, new = vim.tbl_count(state.unseen) }
    for _, s in ipairs(state.sessions) do
        if s.status == "busy" then
            c.busy = c.busy + 1
        elseif s.status == "waiting" then
            c.waiting = c.waiting + 1
        end
    end
    for _, a in ipairs(state.subagents) do
        if a.state == "running" then
            c.running = c.running + 1
        end
    end
    for _, j in ipairs(state.jobs) do
        if j.state == "running" then
            c.running = c.running + 1
        end
    end
    return c
end

local function ago(t)
    local d = os.time() - t
    if d < 60 then
        return d .. "s"
    elseif d < 3600 then
        return math.floor(d / 60) .. "m"
    end
    return math.floor(d / 3600) .. "h"
end

local ICON = { busy = "●", idle = "○", waiting = "!", running = "▶", done = "✓", failed = "✗", stale = "?", closed = "·" }

local NS = vim.api.nvim_create_namespace("agent_feed")

-- Linked with default=true so a colorscheme or user :hi override wins.
local HL = {
    AgentFeedHeader = "Title",
    AgentFeedHint = "Comment",
    AgentFeedName = "Identifier",
    AgentFeedDesc = "Normal",
    AgentFeedDim = "Comment",
    AgentFeedBusy = "DiagnosticWarn",
    AgentFeedIdle = "Comment",
    AgentFeedWaiting = "DiagnosticError",
    AgentFeedRunning = "DiagnosticInfo",
    AgentFeedDone = "DiagnosticOk",
    AgentFeedFailed = "DiagnosticError",
    AgentFeedStale = "DiagnosticHint",
    AgentFeedNew = "DiagnosticOk",
    AgentFeedNewLine = "DiffAdd",
    AgentFeedFocus = "Special",
}

-- Bold needs a definition of its own, so these follow the diagnostic colours instead of linking.
local STATUS_HL = {
    AgentFeedStatusWaiting = "DiagnosticError",
    AgentFeedStatusNew = "DiagnosticOk",
}

local STATE_HL = {
    busy = "AgentFeedBusy",
    idle = "AgentFeedIdle",
    waiting = "AgentFeedWaiting",
    running = "AgentFeedRunning",
    done = "AgentFeedDone",
    failed = "AgentFeedFailed",
    stale = "AgentFeedStale",
}

local function define_highlights()
    for name, link in pairs(HL) do
        vim.api.nvim_set_hl(0, name, { link = link, default = true })
    end
    for name, from in pairs(STATUS_HL) do
        local src = vim.api.nvim_get_hl(0, { name = from, link = false })
        vim.api.nvim_set_hl(0, name, { fg = src.fg, ctermfg = src.ctermfg, bold = true, default = true })
    end
end

local function pad(text, width)
    return text .. string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
end

local function row_key(m)
    if not m then
        return nil
    end
    return (m.session and "s:" .. m.session.sessionId) or (m.agent and "a:" .. m.agent.id)
        or (m.job and "j:" .. m.job.id)
        or (m.closed and "c:" .. m.closed.sessionId)
end

local function duration(seconds)
    if seconds < 60 then
        return seconds .. "s"
    elseif seconds < 3600 then
        return math.floor(seconds / 60) .. "m"
    end
    return ("%dh%02dm"):format(math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

-- Names the account on a row; empty when there is only one
local function account_tag(account)
    local accounts = config.options.accounts
    if #accounts == 1 then
        return ""
    end
    local width = 0
    for _, a in ipairs(accounts) do
        width = math.max(width, vim.fn.strdisplaywidth(a.name))
    end
    return pad(account.name, width) .. " "
end

local CLOSED_LABEL_WIDTH = 60

-- The title is capped so the last prompt always gets some room.
local function closed_label(c, width)
    if not c.last_prompt then
        return fit(c.title, width), ""
    end
    local name = fit(c.title, math.floor(width / 2))
    return name, fit(" · " .. c.last_prompt, width - vim.fn.strdisplaywidth(name))
end

local function render()
    if not (panel.buf and vim.api.nvim_buf_is_valid(panel.buf)) then
        return
    end
    local lines, meta, marks = {}, {}, {}
    -- Each segment is { text, hl_group|nil }; byte offsets are recorded for extmarks.
    local function add(segments, m, line_hl)
        if line_hl then
            table.insert(marks, { #lines, 0, nil, nil, line_hl })
        end
        local text, col = "", 0
        for _, seg in ipairs(segments) do
            if seg[2] then
                table.insert(marks, { #lines, col, col + #seg[1], seg[2] })
            end
            text = text .. seg[1]
            col = col + #seg[1]
        end
        table.insert(lines, text)
        meta[#lines] = m
    end

    add({ { "Sessions", "AgentFeedHeader" }, { "  ? help", "AgentFeedHint" } })
    for _, s in ipairs(state.sessions) do
        local hl = STATE_HL[s.status]
        local new = state.unseen["s:" .. s.sessionId] ~= nil
        local h = hydra.by_upstream[s.sessionId]
        local focused = state.focus and (state.focus == s.sessionId or (h and h.sessionId == state.focus))
        local name = fit(s.name or s.sessionId, 16)
        local segs = {
            { " " },
            { focused and "▸" or " ", "AgentFeedFocus" },
            { ICON[s.status] or " ", hl },
            { " " },
            { name, "AgentFeedName" },
            { new and " ✦" or "", "AgentFeedNew" },
            { string.rep(" ", 18 - vim.fn.strdisplaywidth(name) - (new and 2 or 0)) },
            { " " },
            { pad(fit(title(s) or "", 44), 44), "AgentFeedDesc" },
            { " " },
            { pad(s.status or "?", 7), hl },
            { " " },
            { ("%5s"):format(s.context or ""), "AgentFeedDim" },
            { " " },
            { pad(s.kind == "bg" and "bg" or s.entrypoint == "cli" and "tmux" or h and "hydra" or "nvim", 5), "AgentFeedDim" },
            { " " },
            { account_tag(s.account), "AgentFeedDim" },
            { vim.fn.fnamemodify(s.cwd or "", ":~"), "AgentFeedDim" },
        }
        if s.status == "waiting" then
            table.insert(segs, { "  ← " .. (s.waitingFor or "input"), "AgentFeedWaiting" })
        elseif s.status == "running" then
            local more = #s.tasks > 1 and (" +%d more"):format(#s.tasks - 1) or ""
            table.insert(segs, { "  ▶ " .. fit(s.tasks[1], 60) .. more, "AgentFeedRunning" })
        end
        add(segs, { session = s }, new and "AgentFeedNewLine" or nil)
    end

    add({})
    add({ { "Subagents", "AgentFeedHeader" } })
    if #state.subagents == 0 then
        add({ { "  (none in the last 2h)", "AgentFeedDim" } })
    end
    for _, a in ipairs(state.subagents) do
        local hl = STATE_HL[a.state]
        local new = state.unseen[a.id] ~= nil
        add({
            { new and "✦ " or "  ", "AgentFeedNew" },
            { ICON[a.state], hl },
            { " " },
            { pad(a.state, 7), hl },
            { " " },
            { ("%4s"):format(ago(a.mtime)), "AgentFeedDim" },
            { "  " },
            { a.description, "AgentFeedDesc" },
            { "  " },
            { ("[%s · %s]"):format(a.agent_type, fit(label(a.session), 32)), "AgentFeedDim" },
        }, { agent = a }, new and "AgentFeedNewLine" or nil)
    end

    if #state.jobs > 0 then
        add({})
        add({ { "Jobs", "AgentFeedHeader" } })
    end
    for _, j in ipairs(state.jobs) do
        local hl = STATE_HL[j.state]
        local new = state.unseen["j:" .. j.id] ~= nil
        local by = j.model and ("%s · %s"):format(j.runner, j.model) or j.runner
        add({
            { new and "✦ " or "  ", "AgentFeedNew" },
            { ICON[j.state], hl },
            { " " },
            { pad(j.state, 7), hl },
            { " " },
            { ("%5s"):format(duration(j.seconds)), "AgentFeedDim" },
            { "  " },
            { j.title, "AgentFeedDesc" },
            { j.state == "failed" and ("  exit %s"):format(j.exit_code) or "", "AgentFeedFailed" },
            { "  " },
            { ("[%s · %s]"):format(by, vim.fn.fnamemodify(j.cwd, ":t")), "AgentFeedDim" },
        }, { job = j }, new and "AgentFeedNewLine" or nil)
    end

    add({})
    add({ { "Recently closed", "AgentFeedHeader" }, { "  <CR> resume in a chat here · t in tmux", "AgentFeedHint" } })
    if #state.closed == 0 then
        add({ { "  (none in the last 6h)", "AgentFeedDim" } })
    end
    for _, c in ipairs(state.closed) do
        local name, prompt = closed_label(c, CLOSED_LABEL_WIDTH)
        add({
            { "  " },
            { ICON.closed, "AgentFeedIdle" },
            { " " },
            { ("%4s"):format(ago(c.mtime)), "AgentFeedDim" },
            { "  " },
            { name, "AgentFeedDesc" },
            { prompt, "AgentFeedDim" },
            { string.rep(" ", CLOSED_LABEL_WIDTH - vim.fn.strdisplaywidth(name .. prompt)) },
            { " " },
            { ("%5s"):format(c.context or ""), "AgentFeedDim" },
            { " " },
            { pad(hydra.by_upstream[c.sessionId] and "hydra" or "", 5), "AgentFeedDim" },
            { " " },
            { account_tag(c.account), "AgentFeedDim" },
            { vim.fn.fnamemodify(c.cwd or "", ":~"), "AgentFeedDim" },
        }, { closed = c })
    end

    -- Rows move between polls (sessions start or end, lists reorder), so the cursor follows its row's
    -- session rather than its line number; otherwise <CR> can open whatever slid under it.
    local win = panel.win and vim.api.nvim_win_is_valid(panel.win) and panel.win
    local cursor = win and vim.api.nvim_win_get_cursor(win)
    local key = cursor and row_key(panel.lines_meta[cursor[1]])

    panel.lines_meta = meta
    vim.bo[panel.buf].modifiable = true
    vim.api.nvim_buf_set_lines(panel.buf, 0, -1, false, lines)
    vim.bo[panel.buf].modifiable = false
    if key then
        for i, m in pairs(meta) do
            if row_key(m) == key then
                if i ~= cursor[1] then
                    vim.api.nvim_win_set_cursor(win, { i, cursor[2] })
                end
                break
            end
        end
    end
    vim.api.nvim_buf_clear_namespace(panel.buf, NS, 0, -1)
    for _, m in ipairs(marks) do
        local opts = m[5] and { line_hl_group = m[5], priority = 10 } or { end_col = m[3], hl_group = m[4] }
        vim.api.nvim_buf_set_extmark(panel.buf, NS, m[1], m[2], opts)
    end
end

local apply
local polling = false

local function poll()
    if polling then
        return
    end
    pcall(record_focus)
    local ok, sessions, subagents = pcall(scan)
    if not ok then
        return
    end
    local verify = vim.iter(sessions):any(needs_check)
    if verify or (panel.win and vim.api.nvim_win_is_valid(panel.win)) then
        polling = true
        refresh_titles(verify, function()
            polling = false
            apply(sessions, subagents)
        end)
    else
        apply(sessions, subagents)
    end
end

apply = function(sessions, subagents)
    state.jobs = jobs.scan(vim.fn.expand(config.options.jobs_dir), SHOW_DONE_SECS)
    reconcile_waiting(sessions)
    notify_changes(sessions, subagents)
    remember(sessions, subagents)
    state.sessions, state.subagents, state.first_scan = sessions, subagents, false
    if panel.win and vim.api.nvim_win_is_valid(panel.win) then
        state.focus = focused_session()
        refresh_closed(false)
        refresh_hydra(false, render)
    end
    local listed = {}
    for _, s in ipairs(sessions) do
        listed["s:" .. s.sessionId] = true
    end
    for _, a in ipairs(subagents) do
        listed[a.id] = true
    end
    for _, j in ipairs(state.jobs) do
        listed["j:" .. j.id] = true
    end
    for id, at in pairs(state.unseen) do
        if not listed[id] or os.time() - at > NEW_SECS then
            state.unseen[id] = nil
        end
    end
    render()
end

local function recent_activity(path, max_messages)
    local lines = tail_lines(path, 262144)
    local messages = {}
    for i = #lines, 1, -1 do
        local rec = decode(lines[i])
        if rec and rec.type == "assistant" and rec.message and type(rec.message.content) == "table" then
            local parts = {}
            for _, c in ipairs(rec.message.content) do
                if c.type == "text" then
                    table.insert(parts, c.text)
                elseif c.type == "tool_use" then
                    local input = c.input or {}
                    local detail = input.description or input.command or input.file_path or input.pattern or ""
                    table.insert(parts, ("`%s` %s"):format(c.name, tostring(detail):gsub("\n.*", " …")))
                end
            end
            if #parts > 0 then
                table.insert(messages, 1, table.concat(parts, "\n"))
                if #messages >= max_messages then
                    break
                end
            end
        end
    end
    return #messages > 0 and table.concat(messages, "\n\n---\n\n") or "(no assistant output yet)"
end

-- Runners that drive Claude Code log its stream-json, which reads like a transcript; other logs are shown as they are.
local function job_output(job)
    if not job.log then
        return "(this job has no log)"
    end
    if job.log:match("%.jsonl$") then
        return recent_activity(job.log, 5)
    end
    local lines = tail_lines(job.log, 16384)
    return #lines > 0 and table.concat(vim.list_slice(lines, math.max(1, #lines - 40)), "\n") or "(no output yet)"
end

local function acknowledge(m)
    local key = m and ((m.agent and m.agent.id) or (m.job and "j:" .. m.job.id) or (m.session and "s:" .. m.session.sessionId))
    if key and state.unseen[key] then
        state.unseen[key] = nil
        render()
    end
end

local function mark_read()
    acknowledge(panel.lines_meta[vim.api.nvim_win_get_cursor(0)[1]])
end

function M.mark_all_read()
    state.unseen = {}
    render()
end

local function preview()
    local m = panel.lines_meta[vim.api.nvim_win_get_cursor(0)[1]]
    local path, title
    if m and m.agent then
        path, title = m.agent.path, m.agent.description
    elseif m and m.session then
        path, title = session_transcript(m.session), label(m.session)
    elseif m and m.closed then
        path, title = m.closed.path, m.closed.title
    end
    acknowledge(m)
    local output = m and m.job and job_output(m.job)
    if output then
        title = m.job.title
    elseif not path then
        vim.notify("Nothing to preview on this line; move to a session, subagent or job row", vim.log.levels.INFO, { title = "Agents" })
        return
    end
    local text = vim.split(output or recent_activity(path, 5), "\n")
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, text)
    vim.bo[buf].filetype = "markdown"
    local width = math.min(100, vim.o.columns - 4)
    local height = math.min(#text + 1, vim.o.lines - 6)
    vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = height,
        row = math.floor((vim.o.lines - height) / 2),
        col = math.floor((vim.o.columns - width) / 2),
        border = "rounded",
        title = " " .. fit(title, width - 4) .. " ",
    })
    vim.wo.wrap = true
    vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf })
end

-- CodeCompanion's ACP session id is the Claude Code sessionId, so the nvim that owns a chat can find it.
-- These run inside other nvims over RPC as source, so they work even where agent_feed was never loaded.
local FOCUS_CHAT_SRC = [[
local session_id = ...
local ok, chat_mod = pcall(require, "codecompanion.interactions.chat")
if not ok then
    return nil
end
for _, entry in ipairs(chat_mod.buf_get_chat()) do
    local chat = entry.chat
    if chat.acp_connection and chat.acp_connection.session_id == session_id then
        if not chat.ui:is_visible() then
            chat_mod.open({ ui = chat.ui })
        end
        if chat.ui.winnr and vim.api.nvim_win_is_valid(chat.ui.winnr) then
            vim.api.nvim_set_current_win(chat.ui.winnr)
        end
        return vim.env.TMUX_PANE or ""
    end
end
return nil
]]

-- A killed session's chat stays open so its transcript stays readable; the marker says why it no longer answers.
local MARK_STOPPED_SRC = [[
local session_id, text = ...
local ok, chat_mod = pcall(require, "codecompanion.interactions.chat")
if not ok then
    return nil
end
for _, entry in ipairs(chat_mod.buf_get_chat()) do
    local chat = entry.chat
    if chat.acp_connection and chat.acp_connection.session_id == session_id and vim.api.nvim_buf_is_valid(chat.bufnr) then
        local ns = vim.api.nvim_create_namespace("agent_feed_stopped")
        vim.api.nvim_buf_clear_namespace(chat.bufnr, ns, 0, -1)
        local last = vim.api.nvim_buf_line_count(chat.bufnr) - 1
        vim.api.nvim_buf_set_extmark(chat.bufnr, ns, last, 0, { virt_lines = { { { text, "DiagnosticWarn" } } } })
        return "marked"
    end
end
return nil
]]

-- opts.title is codecompanion-history's regenerated title; chat.title is only set by an explicit set_title.
-- cc_approval_pending is maintained by track_approvals below, which sets cc_tracks_approvals. Other nvims may run
-- an older copy, so both names stay fixed.
local CHAT_INFO_SRC = [[
local ok, chat_mod = pcall(require, "codecompanion.interactions.chat")
local info = {}
if ok then
    for _, entry in ipairs(chat_mod.buf_get_chat()) do
        local chat = entry.chat
        local sid = chat.acp_connection and chat.acp_connection.session_id
        if sid then
            local t = (chat.opts and chat.opts.title) or chat.title
            info[sid] = {
                title = (t and t ~= "" and t ~= "Deciding title...") and t or nil,
                approval = vim.b[chat.bufnr].cc_approval_pending == true,
                tracked = vim.g.cc_tracks_approvals == true,
            }
        end
    end
end
return info
]]

local RUNTIME_DIR = vim.env.XDG_RUNTIME_DIR or ("/run/user/" .. uv.getuid())

local function other_nvim_addrs()
    return vim.tbl_filter(function(addr)
        return addr ~= vim.v.servername
    end, vim.fn.glob(RUNTIME_DIR .. "/nvim*.[0-9]*.0", false, true))
end

-- Each nvim running the feed publishes the chat its cursor is in, keyed by its pid, so whichever nvim shows
-- the panel can mark the chat in the tmux pane you are looking at.
local FOCUS_PREFIX = RUNTIME_DIR .. "/agent-feed-focus."
local own_focus = { written = false }

local function chat_session_in(win)
    if not (win and vim.api.nvim_win_is_valid(win)) then
        return nil
    end
    local ok, chat_mod = pcall(require, "codecompanion.interactions.chat")
    if not ok then
        return nil
    end
    local buf = vim.api.nvim_win_get_buf(win)
    for _, entry in ipairs(chat_mod.buf_get_chat()) do
        if entry.chat.bufnr == buf then
            return entry.chat.acp_connection and entry.chat.acp_connection.session_id
        end
    end
    return nil
end

-- Moving into the panel keeps the chat you came from.
record_focus = function()
    local win = vim.api.nvim_get_current_win()
    if win == panel.win then
        win = vim.fn.win_getid(vim.fn.winnr("#"))
    end
    local sid = chat_session_in(win)
    if own_focus.written and own_focus.session == sid then
        return
    end
    own_focus.session, own_focus.written = sid, true
    local path = FOCUS_PREFIX .. vim.fn.getpid()
    local f = io.open(path .. ".tmp", "w")
    if f then
        f:write(vim.json.encode({ pane = vim.env.TMUX_PANE or vim.NIL, session = sid or vim.NIL }))
        f:close()
        os.rename(path .. ".tmp", path)
    end
end

local function active_tmux_pane()
    if not vim.env.TMUX then
        return nil
    end
    local best, best_at
    for _, line in ipairs(vim.fn.systemlist({ "timeout", "1", "tmux", "list-clients", "-F", "#{client_activity} #{pane_id}" })) do
        local at, pane = line:match("^(%d+) (%%%d+)$")
        if at and (not best_at or tonumber(at) > best_at) then
            best, best_at = pane, tonumber(at)
        end
    end
    return best
end

focused_session = function()
    local pane = active_tmux_pane()
    if not pane or pane == vim.env.TMUX_PANE then
        return own_focus.session
    end
    for _, s in ipairs(state.sessions) do
        if s.entrypoint == "cli" and s.tmux and s.tmux:match("(%%%d+)$") == pane then
            return s.sessionId
        end
    end
    for _, path in ipairs(vim.fn.glob(FOCUS_PREFIX .. "*", false, true)) do
        local pid = tonumber(path:match("%.(%d+)$"))
        if pid and not pid_alive(pid) then
            os.remove(path)
        elseif pid then
            local f = decode(read_file(path) or "")
            if f and f.pane == pane then
                return f.session
            end
        end
    end
    return nil
end

local function ppid_of(pid)
    local stat = read_file("/proc/" .. pid .. "/stat")
    return stat and tonumber(stat:match("^%d+ %b() %S+ (%d+)"))
end

local function cmdline_of(pid)
    return (read_file("/proc/" .. pid .. "/cmdline") or ""):gsub("%z", " ")
end

-- An SDK session's claude runs under claude-agent-acp, spawned by the nvim --embed server that owns the chat.
-- When the TUI dies (its tmux pane closed) that server gets reparented and stops answering RPC.
local function owning_nvim(pid)
    for _ = 1, 6 do
        pid = ppid_of(pid)
        if not pid or pid <= 1 then
            return nil
        end
        if cmdline_of(pid):match("^nvim .*%-%-embed") then
            local ui = ppid_of(pid)
            return pid, ui ~= nil and cmdline_of(ui):match("^nvim ") ~= nil
        end
    end
    return nil
end

-- vim.rpcrequest has no timeout, so one hung or orphaned nvim would freeze this one; a client process can be killed.
-- coreutils timeout does the killing because vim.system's timer dies with this nvim and would leak the client.
local RPC_TIMEOUT = "1"

local function remote_cmd(addr, src, args)
    local expr = ("json_encode(luaeval('loadstring(vim.base64.decode(_A[1]))(unpack(_A[2]))', [%s, %s]))"):format(
        vim.fn.string(vim.base64.encode(src)),
        vim.fn.string(args)
    )
    return { "timeout", "-k", "1", RPC_TIMEOUT, "nvim", "--clean", "--headless", "--server", addr, "--remote-expr", expr }
end

local function parse_remote(res)
    local v = res.code == 0 and decode(vim.trim(res.stdout or "")) or nil
    return (type(v) == "table" or type(v) == "string") and v or nil
end

local function run_in(addr, src, args)
    local ok, proc = pcall(vim.system, remote_cmd(addr, src, args), { text = true })
    return ok and parse_remote(proc:wait()) or nil
end

local function run_in_async(addr, src, args, on_result)
    local ok = pcall(vim.system, remote_cmd(addr, src, args), { text = true }, function(res)
        vim.schedule(function()
            on_result(parse_remote(res))
        end)
    end)
    if not ok then
        on_result(nil)
    end
end

local function focus_chat_anywhere(session_id, nvim_pid)
    local here = loadstring(FOCUS_CHAT_SRC)(session_id)
    if here then
        return here
    end
    local addrs = nvim_pid and vim.fn.glob(RUNTIME_DIR .. "/nvim*." .. nvim_pid .. ".0", false, true) or {}
    if #addrs == 0 then
        addrs = other_nvim_addrs()
    end
    for _, addr in ipairs(addrs) do
        local pane = run_in(addr, FOCUS_CHAT_SRC, { session_id })
        if type(pane) == "string" then
            return pane
        end
    end
    return nil
end

M.focus_chat = focus_chat_anywhere

local STOPPED_TEXT = "■ Session stopped. Resume it from the agent feed (Recently closed)."

local function mark_stopped_anywhere(session_id)
    if loadstring(MARK_STOPPED_SRC)(session_id, STOPPED_TEXT) then
        return
    end
    for _, addr in ipairs(other_nvim_addrs()) do
        run_in_async(addr, MARK_STOPPED_SRC, { session_id, STOPPED_TEXT }, function() end)
    end
end

local CHAT_INFO_REFRESH_SECS = 10
local chat_info, chat_info_at = {}, 0

refresh_titles = function(force, done)
    if not force and os.time() - chat_info_at < CHAT_INFO_REFRESH_SECS then
        return done()
    end
    chat_info_at = os.time()
    local all = loadstring(CHAT_INFO_SRC)()
    local addrs = other_nvim_addrs()
    local remaining = #addrs
    if remaining == 0 then
        chat_info = all
        return done()
    end
    for _, addr in ipairs(addrs) do
        run_in_async(addr, CHAT_INFO_SRC, {}, function(remote)
            if type(remote) == "table" then
                all = vim.tbl_extend("force", all, remote)
            end
            remaining = remaining - 1
            if remaining == 0 then
                chat_info = all
                done()
            end
        end)
    end
end

-- A chat attached through hydra reports hydra's session id, not Claude's.
local function chat_for(s)
    local h = hydra.by_upstream[s.sessionId]
    return chat_info[s.sessionId] or (h and chat_info[h.sessionId])
end

title = function(s)
    local info = chat_for(s)
    return (info and info.title) or s.ai_title
end

-- Claude Code marks an SDK session "permission prompt" whenever it asks the client about a tool, including
-- ones codecompanion approves on its own, so trust the chat's approval state when its nvim reports one.
needs_check = function(s)
    return s.status == "waiting" and s.waitingFor == "permission prompt" and s.entrypoint ~= "cli"
end

reconcile_waiting = function(sessions)
    for _, s in ipairs(sessions) do
        local info = chat_for(s)
        if needs_check(s) and info and info.tracked and not info.approval then
            s.status, s.waitingFor = "busy", nil
        end
    end
end

label = function(s)
    return title(s) or s.name or s.sessionId
end

local function select_tmux_pane(pane)
    vim.fn.system({ "tmux", "select-window", "-t", pane })
    vim.fn.system({ "tmux", "select-pane", "-t", pane })
end

local function tmux_window(cwd, name, cmd)
    if not vim.env.TMUX then
        vim.notify("Not inside tmux. Run: " .. table.concat(cmd, " "), vim.log.levels.WARN, { title = "Agents" })
        return false
    end
    local out = vim.fn.system(vim.list_extend({ "tmux", "new-window", "-c", cwd or vim.fn.getcwd(), "-n", fit(name, 20) }, cmd))
    if vim.v.shell_error ~= 0 then
        vim.notify("Couldn't open a tmux window: " .. vim.trim(out), vim.log.levels.ERROR, { title = "Agents" })
        return false
    end
    return true
end

local function forget_closed(id)
    resumed[id] = true
    state.closed = vim.tbl_filter(function(x)
        return x.sessionId ~= id
    end, state.closed)
    render()
end

local LOADING_NS = vim.api.nvim_create_namespace("agent_feed_loading")
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

-- session/load is a synchronous request that blocks input until the replay ends; vim.wait still runs
-- scheduled callbacks, so the timer can redraw the spinner while it waits.
local function loading_indicator(bufnr)
    local timer = uv.new_timer()
    local frame, text, mark = 1, "Connecting to the agent…", nil
    local function draw()
        if not vim.api.nvim_buf_is_valid(bufnr) then
            return false
        end
        local last = vim.api.nvim_buf_line_count(bufnr) - 1
        mark = vim.api.nvim_buf_set_extmark(bufnr, LOADING_NS, last, 0, {
            id = mark,
            virt_lines = { { { SPINNER[frame] .. " " .. text, "DiagnosticInfo" } } },
        })
        return true
    end
    local function stop()
        if not timer:is_closing() then
            timer:stop()
            timer:close()
        end
        if vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_clear_namespace(bufnr, LOADING_NS, 0, -1)
        end
    end
    draw()
    timer:start(100, 100, vim.schedule_wrap(function()
        if timer:is_closing() then
            return
        end
        frame = frame % #SPINNER + 1
        if not draw() then
            return stop()
        end
        vim.cmd.redraw()
    end))
    return {
        set = function(t)
            text = t
            draw()
            vim.cmd.redraw()
        end,
        stop = stop,
    }
end

-- Opening a chat normally sends session/new before anything can be loaded, which leaves an empty session
-- behind (a live agent, under hydra). Presetting session_id makes the chat's own connect skip that, then
-- session/load attaches it to the chosen one. The chat window's cwd is set first because the load sends getcwd().
function M.open_in_chat(target)
    if panel.win and vim.api.nvim_get_current_win() == panel.win then
        vim.cmd("wincmd p")
    end
    local ok, chat = pcall(require("codecompanion.interactions.chat").new, { adapter = target.adapter, title = target.title })
    if not ok or not chat then
        vim.notify("Couldn't open a " .. target.adapter .. " chat: " .. tostring(chat), vim.log.levels.ERROR, { title = "Agents" })
        return
    end
    local conn = require("codecompanion.acp").new({ adapter = chat.adapter, chat = chat })
    conn.session_id = target.session_id
    chat.acp_connection = conn
    local win = chat.ui and chat.ui.winnr
    local in_chat_win = function(fn)
        if win and vim.api.nvim_win_is_valid(win) then
            return vim.api.nvim_win_call(win, fn)
        end
        return fn()
    end
    if target.cwd and vim.fn.isdirectory(target.cwd) == 1 then
        in_chat_win(function()
            vim.cmd.lcd(vim.fn.fnameescape(target.cwd))
        end)
    end
    local loading = loading_indicator(chat.bufnr)
    local deadline = uv.now() + 30000
    local function load()
        if not conn:is_ready() then
            if uv.now() > deadline then
                loading.stop()
                return vim.notify("The agent didn't connect within 30s", vim.log.levels.ERROR, { title = "Agents" })
            end
            return vim.defer_fn(load, 200)
        end
        loading.set("Loading chat history…")
        local updates = {}
        local loaded = in_chat_win(function()
            return conn:load_session(target.session_id, {
                on_session_update = function(update, opts)
                    -- restore_session reads the update's own fields before codecompanion #3523, and .update since
                    table.insert(updates, vim.tbl_extend("force", update, { update = update, session_id = opts and opts.session_id }))
                end,
            })
        end)
        if not loaded then
            loading.stop()
            return vim.notify("Couldn't load " .. (target.title or target.session_id), vim.log.levels.ERROR, { title = "Agents" })
        end
        require("codecompanion.interactions.chat.acp.commands").link_buffer_to_session(chat.bufnr, conn.session_id)
        loading.stop()
        require("codecompanion.interactions.chat.acp.render").restore_session(chat, updates)
        if target.title then
            chat:set_title(target.title)
        end
        chat:update_metadata()
        require("codecompanion.utils").fire("ACPChatRestored", {
            bufnr = chat.bufnr,
            id = chat.id,
            session_id = conn.session_id,
            title = chat.title,
        })
    end
    load()
end

-- Sessions hydra knows are loaded through it so they keep running after this nvim quits; the rest load
-- straight into claude-agent-acp, which resumes Claude's own transcript. Returns nil when the account has no
-- adapter for it: another account's adapter wouldn't find the session.
local function chat_target(account, claude_session_id, title, cwd)
    local h = hydra.by_upstream[claude_session_id]
    local key = h and "hydra" or "claude"
    local adapter = account.adapters[key]
    if not adapter then
        vim.notify(
            ("Can't open this session in a chat: account %s has no adapters.%s. Press t in the panel to open it in tmux."):format(account.name, key),
            vim.log.levels.WARN,
            { title = "Agents" }
        )
        return nil
    end
    if h then
        return { adapter = adapter, session_id = h.sessionId, title = title or h.title, cwd = h.cwd or cwd }
    end
    return { adapter = adapter, session_id = claude_session_id, title = title, cwd = cwd }
end

local function resume_in_chat(c)
    local target = chat_target(c.account, c.sessionId, c.title, c.cwd)
    if target then
        M.open_in_chat(target)
        forget_closed(c.sessionId)
    end
end

-- The tmux server may carry another account's CLAUDE_CONFIG_DIR, so it is always set or cleared. The default
-- folder needs it cleared: when it is set, Claude Code looks for .claude.json inside the folder instead of in ~.
local function claude_cmd(account, args)
    local env = account.dir == vim.fn.expand("~/.claude") and { "env", "-u", "CLAUDE_CONFIG_DIR" }
        or { "env", "CLAUDE_CONFIG_DIR=" .. account.dir }
    return vim.list_extend(vim.list_extend(env, { "claude" }), args)
end

local function resume_in_tmux(c)
    local h = hydra.by_upstream[c.sessionId]
    local cmd = h and { "hydra-acp", "--session", h.sessionId } or claude_cmd(c.account, { "--resume", c.sessionId })
    if tmux_window(c.cwd, c.title, cmd) then
        forget_closed(c.sessionId)
    end
end

local function jump()
    local m = panel.lines_meta[vim.api.nvim_win_get_cursor(0)[1]]
    if m and m.closed then
        return resume_in_chat(m.closed)
    end
    if m and m.job then
        return preview()
    end
    local s = m and (m.session or (m.agent and m.agent.session))
    if not s then
        return
    end
    acknowledge(m)
    if s.entrypoint == "cli" then
        local pane = s.tmux and s.tmux:match("(%%%d+)$")
        if pane then
            select_tmux_pane(pane)
        elseif s.kind == "bg" then
            tmux_window(s.cwd, label(s), claude_cmd(s.account, { "attach", s.jobId or s.sessionId:sub(1, 8) }))
        end
        return
    end
    local nvim_pid, has_ui = owning_nvim(s.pid)
    local h = not nvim_pid and hydra.by_upstream[s.sessionId]
    if h then
        local pane = (h.attachedClients or 0) > 0 and focus_chat_anywhere(h.sessionId)
        if not pane then
            local target = chat_target(s.account, s.sessionId, title(s), s.cwd)
            return target and M.open_in_chat(target)
        end
        if pane ~= "" and pane ~= vim.env.TMUX_PANE then
            select_tmux_pane(pane)
        end
        return
    end
    if nvim_pid and not has_ui then
        vim.notify(
            ("%s lives in nvim %d, which lost its window and can't be reached. `kill %d` to clean it up."):format(label(s), nvim_pid, nvim_pid),
            vim.log.levels.WARN,
            { title = "Agents" }
        )
        return
    end
    local pane = focus_chat_anywhere(s.sessionId, nvim_pid)
    if not pane then
        vim.notify("Couldn't find the chat for " .. label(s) .. " in any running nvim", vim.log.levels.WARN, { title = "Agents" })
    elseif pane ~= "" and pane ~= vim.env.TMUX_PANE then
        select_tmux_pane(pane)
    end
end

local function open_in_tmux()
    local m = panel.lines_meta[vim.api.nvim_win_get_cursor(0)[1]]
    if m and m.closed then
        return resume_in_tmux(m.closed)
    end
    local s = m and m.session
    local h = s and hydra.by_upstream[s.sessionId]
    if h then
        acknowledge(m)
        return tmux_window(s.cwd, label(s), { "hydra-acp", "--session", h.sessionId })
    end
    vim.notify("t works on closed rows and hydra sessions", vim.log.levels.INFO, { title = "Agents" })
end

-- `session kill` stops the agent but keeps the record, so the session stays resumable from the closed list.
local function hydra_kill(id, name)
    vim.system({ "timeout", "10", "hydra-acp", "session", "kill", id }, { text = true }, function(res)
        vim.schedule(function()
            if res.code ~= 0 then
                return vim.notify("Couldn't kill " .. name .. ": " .. vim.trim(res.stderr or res.stdout or ""), vim.log.levels.ERROR, { title = "Agents" })
            end
            vim.notify("Killed " .. name .. "; it can be resumed from Recently closed", vim.log.levels.INFO, { title = "Agents" })
            mark_stopped_anywhere(id)
            closed_at = 0
            refresh_hydra(true, poll)
        end)
    end)
end

local function kill_session()
    local m = panel.lines_meta[vim.api.nvim_win_get_cursor(0)[1]]
    local s = m and m.session
    local h = s and hydra.by_upstream[s.sessionId]
    if not h then
        local msg = m and m.closed and "That session has already stopped" or "x works on hydra sessions"
        return vim.notify(msg, vim.log.levels.INFO, { title = "Agents" })
    end
    local name = label(s)
    local warnings = {}
    if s.status == "busy" or s.status == "running" then
        table.insert(warnings, "it is still working")
    end
    if (h.attachedClients or 0) > 0 then
        table.insert(warnings, "a chat is attached to it")
    end
    local prompt = ("Kill %s?%s"):format(name, #warnings > 0 and (" (" .. table.concat(warnings, ", ") .. ")") or "")
    if vim.fn.confirm(prompt, "&Kill\n&Cancel", 2) ~= 1 then
        return
    end
    hydra_kill(h.sessionId, name)
end

-- Everything that can be picked up: hydra sessions no client is attached to, then recently closed ones.
function M.resume_picker()
    refresh_hydra(true, function()
        refresh_closed(true)
        local items = {}
        for _, s in ipairs(state.sessions) do
            local h = hydra.by_upstream[s.sessionId]
            if h and (h.attachedClients or 0) == 0 then
                table.insert(items, { id = s.sessionId, account = s.account, title = title(s) or h.title or s.sessionId, cwd = s.cwd, context = s.context, when = "live", tag = "hydra" })
            end
        end
        for _, c in ipairs(state.closed) do
            table.insert(items, { id = c.sessionId, account = c.account, title = c.title, cwd = c.cwd, context = c.context, when = ago(c.mtime), tag = hydra.by_upstream[c.sessionId] and "hydra" or "", closed = c })
        end
        if #items == 0 then
            return vim.notify("Nothing to resume", vim.log.levels.INFO, { title = "Agents" })
        end
        vim.ui.select(items, {
            prompt = "Resume session",
            format_item = function(it)
                local text = it.closed and table.concat({ closed_label(it.closed, 60) }) or fit(it.title, 60)
                return ("%-5s %s %5s %-5s %s"):format(it.when, pad(text, 60), it.context or "", it.tag, account_tag(it.account) .. vim.fn.fnamemodify(it.cwd or "", ":~"))
            end,
        }, function(it)
            if not it then
                return
            end
            if it.closed then
                return resume_in_chat(it.closed)
            end
            local target = chat_target(it.account, it.id, it.title, it.cwd)
            if target then
                M.open_in_chat(target)
            end
        end)
    end)
end

local help

local function panel_keys()
    return {
        { "<CR>", "Jump to the session (a subagent jumps to its parent, a job shows its output); open a closed or unattached one in a chat here", jump },
        { "t", "Open a closed or hydra session in a new tmux window", open_in_tmux },
        { "x", "Kill a hydra session (stops its agent; still resumable)", kill_session },
        { "K", "Preview recent output", preview },
        { "r", "Mark this row read", mark_read },
        { "R", "Mark everything read", M.mark_all_read },
        { "?", "Show this help", help },
        { "q", "Close the panel", M.toggle },
    }
end

help = function()
    local lines = { "Keys in the panel", "" }
    for _, k in ipairs(panel_keys()) do
        table.insert(lines, ("  %-6s %s"):format(k[1], k[2]))
    end
    local global = config.options.keymaps
    vim.list_extend(lines, { "", "Keys anywhere", "" })
    for _, k in ipairs({
        { global.toggle, "Toggle the panel (also :AgentFeed)" },
        { global.mark_all_read, "Mark everything read" },
        { global.resume, "Pick a session to resume (also :AgentResume)" },
    }) do
        if k[1] then
            table.insert(lines, ("  %-11s %s"):format(k[1], k[2]))
        end
    end
    vim.list_extend(lines, {
        "",
        "Closed sessions hydra knows reopen through it (tagged hydra) and keep running after nvim quits;",
        "others reopen in a regular Claude chat.",
        "",
        "Icons",
        "",
        "  ● busy   ○ idle   ! waiting for you   · closed",
        "  ▶ running (a session's turn is over, but its background task isn't)   ✓ done   ✗ failed",
        "  ? stale (a subagent quiet for 15m, or a job whose process is gone)",
        "  ✦ finished, not yet viewed (also counted in the statusline)",
        "  ▸ the session your cursor is in (the chat in the active tmux pane, or the last chat window here)",
    })
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    local width = math.min(100, vim.o.columns - 4)
    vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = #lines,
        row = math.floor((vim.o.lines - #lines) / 2),
        col = math.floor((vim.o.columns - width) / 2),
        border = "rounded",
        title = " Agent feed ",
    })
    for _, key in ipairs({ "q", "?", "<Esc>" }) do
        vim.keymap.set("n", key, "<cmd>close<cr>", { buffer = buf })
    end
end

function M.toggle()
    if panel.win and vim.api.nvim_win_is_valid(panel.win) then
        vim.api.nvim_win_close(panel.win, true)
        panel.win = nil
        return
    end
    if not (panel.buf and vim.api.nvim_buf_is_valid(panel.buf)) then
        panel.buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_name(panel.buf, "agent-feed")
        vim.bo[panel.buf].bufhidden = "hide"
        for _, k in ipairs(panel_keys()) do
            vim.keymap.set("n", k[1], k[3], { buffer = panel.buf, desc = k[2] })
        end
    end
    vim.cmd("botright 14split")
    panel.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(panel.win, panel.buf)
    local wo = vim.wo[panel.win]
    wo.number = false
    wo.relativenumber = false
    wo.signcolumn = "no"
    wo.wrap = false
    wo.winfixheight = true
    wo.cursorline = true
    wo.cursorlineopt = "both"
    refresh_closed(true)
    refresh_hydra(true, render)
    render()
    refresh_titles(true, render)
end

function M.statusline()
    local c = counts()
    if c.busy + c.waiting + c.running + c.new == 0 then
        return ""
    end
    local parts = {}
    if c.new > 0 then
        table.insert(parts, "✦ " .. c.new)
    end
    if c.waiting > 0 then
        table.insert(parts, "! " .. c.waiting)
    end
    if c.busy > 0 then
        table.insert(parts, "● " .. c.busy)
    end
    if c.running > 0 then
        table.insert(parts, "▶ " .. c.running)
    end
    return table.concat(parts, " ")
end

-- A highlight group name, which lualine's color option accepts.
function M.statusline_color()
    local c = counts()
    if c.waiting > 0 then
        return "AgentFeedStatusWaiting"
    end
    return c.new > 0 and "AgentFeedStatusNew" or nil
end

-- Claude Code marks an SDK session "permission prompt" even when codecompanion approves the tool itself, so each
-- chat buffer records whether codecompanion is really showing an approval.
local function track_approvals(group)
    local function set_pending(args, pending)
        local bufnr = args.data and args.data.bufnr
        if bufnr and bufnr ~= 0 and vim.api.nvim_buf_is_valid(bufnr) then
            vim.b[bufnr].cc_approval_pending = pending or nil
        end
    end
    for pattern, pending in pairs({
        CodeCompanionToolApprovalRequested = true,
        CodeCompanionToolApprovalFinished = false,
        CodeCompanionChatClosed = false,
    }) do
        vim.api.nvim_create_autocmd("User", {
            group = group,
            pattern = pattern,
            callback = function(args)
                set_pending(args, pending)
            end,
        })
    end
    vim.g.cc_tracks_approvals = true
end

-- Closing a chat (<C-c>) fires ChatClosed while the chat is still registered; quitting nvim only disconnects,
-- so a hydra session survives nvim but not an explicit close. The check waits until this client has detached,
-- so a session another client is still attached to is left running.
local CLOSE_DETACH_MS = 1500

local function kill_hydra_on_close(group)
    vim.api.nvim_create_autocmd("User", {
        group = group,
        pattern = "CodeCompanionChatClosed",
        callback = function(args)
            local bufnr = args.data and args.data.bufnr
            local ok, chat_mod = pcall(require, "codecompanion.interactions.chat")
            local chat = ok and bufnr and chat_mod.buf_get_chat(bufnr)
            local on_hydra = chat and chat.adapter and vim.iter(config.options.accounts):any(function(account)
                return account.adapters.hydra == chat.adapter.name
            end)
            local id = on_hydra and chat.acp_connection and chat.acp_connection.session_id
            if not id then
                return
            end
            local name = (chat.opts and chat.opts.title) or chat.title or id
            vim.defer_fn(function()
                refresh_hydra(true, function()
                    for _, h in pairs(hydra.by_upstream) do
                        if h.sessionId == id and h.status ~= "cold" and (h.attachedClients or 0) == 0 then
                            return hydra_kill(id, name)
                        end
                    end
                end)
            end, CLOSE_DETACH_MS)
        end,
    })
end

local timer

function M.setup(user_opts)
    local opts = config.set(user_opts)
    define_highlights()
    local group = vim.api.nvim_create_augroup("AgentFeed", { clear = true })
    track_approvals(group)
    if opts.kill_hydra_on_close then
        kill_hydra_on_close(group)
    end
    vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = define_highlights })
    vim.api.nvim_create_autocmd({ "WinEnter", "BufWinEnter", "FocusGained" }, {
        group = group,
        callback = function()
            pcall(record_focus)
            if panel.win and vim.api.nvim_win_is_valid(panel.win) then
                state.focus = focused_session()
                render()
            end
        end,
    })
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = group,
        callback = function()
            os.remove(FOCUS_PREFIX .. vim.fn.getpid())
        end,
    })
    poll()
    if timer then
        timer:stop()
    else
        timer = uv.new_timer()
    end
    timer:start(opts.poll_ms, opts.poll_ms, vim.schedule_wrap(poll))
    vim.api.nvim_create_user_command("AgentFeed", M.toggle, {})
    vim.api.nvim_create_user_command("AgentResume", M.resume_picker, {})
    local keys = opts.keymaps
    for _, k in ipairs({
        { keys.toggle, M.toggle, "Toggle agent feed" },
        { keys.mark_all_read, M.mark_all_read, "Mark all finished agents read" },
        { keys.resume, M.resume_picker, "Resume an agent session" },
    }) do
        if k[1] then
            vim.keymap.set("n", k[1], k[2], { desc = k[3] })
        end
    end
end

return M
