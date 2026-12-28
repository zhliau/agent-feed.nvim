-- Run from the repo root: nvim --clean --headless -l tests/accounts.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local tmp = vim.fn.tempname()
local function write(path, lines)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    assert(vim.fn.writefile(lines, path) == 0)
end
local function executable(path, lines)
    write(path, lines)
    assert(vim.fn.setfperm(path, "rwxr-xr-x") == 1)
end

vim.fn.mkdir(tmp .. "/run", "p")
vim.env.XDG_RUNTIME_DIR = tmp .. "/run"
vim.env.TMUX = "fake"
vim.env.PATH = tmp .. "/bin:" .. vim.env.PATH
local hydra_list = vim.json.encode({ { sessionId = "hydra_two", upstreamSessionId = "closed-two-hydra", status = "cold", attachedClients = 0 } })
executable(tmp .. "/bin/hydra-acp", { "#!/bin/sh", "echo '" .. hydra_list .. "'" })
executable(tmp .. "/bin/tmux", { "#!/bin/sh", 'printf "%s\\n" "$@" >> "' .. tmp .. '/tmux.log"' })

local one, two = tmp .. "/one", tmp .. "/account two"
local function live(dir, id)
    write(dir .. "/sessions/1.json", { vim.json.encode({ pid = vim.fn.getpid(), sessionId = id, name = id, status = "idle", cwd = "/" }) })
end
local function closed(dir, id)
    write(dir .. "/projects/p/" .. id .. ".jsonl", { vim.json.encode({ type = "ai-title", aiTitle = "title " .. id, cwd = "/" }) })
end
live(one, "live-one")
closed(one, "closed-one")
live(two, "live-two")
closed(two, "closed-two")
closed(two, "closed-two-hydra")

local opened = {}
package.loaded["codecompanion.interactions.chat"] = {
    buf_get_chat = function()
        return {}
    end,
    new = function(opts)
        table.insert(opened, opts.adapter)
    end,
}
local notes = {}
vim.notify = function(msg)
    table.insert(notes, msg)
end

local feed = require("agent_feed")
feed.setup({
    accounts = {
        { name = "first", dir = one, adapters = { claude = "claude_one", hydra = "hydra_one" } },
        { name = "second", dir = two, adapters = { hydra = "hydra_two" } },
    },
})
feed.toggle()
local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()

local function row(text)
    for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line:find(text, 1, true) then
            return i, line
        end
    end
end
local function press(key, text)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { assert(row(text), "no row for " .. text), 0 })
    vim.fn.maparg(key, "n", false, true).callback()
end
local function ok(name)
    io.stdout:write("ok " .. name .. "\n")
end

assert(vim.wait(5000, function()
    local _, line = row("title closed-two-hydra")
    return line and line:find(" hydra ", 1, true) ~= nil
end), "the panel never showed the hydra session")

for text, account in pairs({ ["live-one"] = "first", ["title closed-one"] = "first", ["live-two"] = "second", ["title closed-two "] = "second" }) do
    local _, line = row(text)
    assert(line and line:find(" " .. account .. " ", 1, true), ("%s isn't listed under %s"):format(text, account))
end
ok("lists both accounts")

press("<CR>", "title closed-two-hydra")
assert(vim.deep_equal(opened, { "hydra_two" }), vim.inspect(opened))
ok("reopens through the account's own hydra adapter")

press("<CR>", "title closed-two ")
assert(#opened == 1, "opened " .. vim.inspect(opened))
assert(notes[#notes]:find("second has no adapters.claude", 1, true), notes[#notes])
assert(row("title closed-two "), "the row is gone")
ok("doesn't fall back to another account")

press("t", "title closed-two ")
local log = table.concat(vim.fn.readfile(tmp .. "/tmux.log"), "\n")
assert(log:find("env\nCLAUDE_CONFIG_DIR=" .. two .. "\nclaude\n--resume\nclosed-two", 1, true), log)
ok("resumes in tmux with the account's folder")

vim.fn.delete(tmp, "rf")
