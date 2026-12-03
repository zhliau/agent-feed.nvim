local M = {}

local TOOLS = {
    { "tmux", "jumping to Claude sessions in other panes and opening sessions in new windows" },
    { "hydra-acp", "sessions that outlive nvim (the claude_hydra adapter)" },
    { "claude", "resuming closed sessions in tmux" },
}

function M.check()
    vim.health.start("agent_feed")
    if vim.fn.has("nvim-0.11") == 1 then
        vim.health.ok("nvim 0.11+")
    else
        vim.health.error("needs nvim 0.11 or newer")
    end
    if pcall(require, "codecompanion") then
        vim.health.ok("codecompanion.nvim found")
    else
        vim.health.warn("codecompanion.nvim not found; sessions can't be opened in chats, the feed still lists them")
    end
    for _, t in ipairs(TOOLS) do
        if vim.fn.executable(t[1]) == 1 then
            vim.health.ok(t[1])
        else
            vim.health.warn(("%s not found; needed for %s"):format(t[1], t[2]))
        end
    end
    local dir = vim.fn.expand(require("agent_feed.config").options.claude_dir)
    if vim.fn.isdirectory(dir .. "/sessions") == 1 then
        vim.health.ok("Claude Code session files in " .. dir .. "/sessions")
    else
        vim.health.warn("No " .. dir .. "/sessions; the feed will be empty")
    end
end

return M
