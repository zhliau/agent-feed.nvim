-- Work done outside Claude Code sessions: local LLM runs, scripts, anything. Each job is a JSON file that its
-- runner writes and rewrites; the README has the fields, and bin/agent-job writes them for any command.
local M = {}

local uv = vim.uv or vim.loop

local function read_json(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local text = f:read("*a")
    f:close()
    local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
    return ok and type(value) == "table" and value or nil
end

local function job_state(raw)
    if type(raw.finished_at) == "number" then
        return (raw.exit_code or 0) == 0 and "done" or "failed"
    end
    -- EPERM means the process exists but belongs to someone else
    local ok, _, err = uv.kill(raw.pid, 0)
    return (ok == 0 or err == "EPERM") and "running" or "stale"
end

-- Newest first. Finished jobs drop out after keep_secs.
function M.scan(dir, keep_secs)
    local jobs, now = {}, os.time()
    for _, path in ipairs(vim.fn.glob(dir .. "/*.json", false, true)) do
        local raw = read_json(path)
        if raw and type(raw.title) == "string" and type(raw.pid) == "number" then
            local state = job_state(raw)
            local stat = uv.fs_stat(path)
            local started = type(raw.started_at) == "number" and raw.started_at or stat and stat.mtime.sec or now
            local ended = state ~= "running" and (raw.finished_at or stat and stat.mtime.sec) or nil
            if not ended or now - ended < keep_secs then
                table.insert(jobs, {
                    id = vim.fn.fnamemodify(path, ":t:r"),
                    title = (raw.title:gsub("%s*\n.*", "")),
                    state = state,
                    exit_code = raw.exit_code,
                    seconds = (ended or now) - started,
                    started = started,
                    runner = type(raw.runner) == "string" and raw.runner or "job",
                    model = type(raw.model) == "string" and raw.model or nil,
                    cwd = type(raw.cwd) == "string" and raw.cwd or "",
                    log = type(raw.log) == "string" and raw.log or nil,
                })
            end
        end
    end
    table.sort(jobs, function(a, b)
        return a.started > b.started
    end)
    return jobs
end

return M
