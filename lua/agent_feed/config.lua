local M = {}

M.defaults = {
    claude_dir = "~/.claude",
    -- Where local LLM runs and other jobs write their files (see "Jobs" in the README)
    jobs_dir = (vim.env.XDG_STATE_HOME or "~/.local/state") .. "/agent-feed/jobs",
    poll_ms = 2000,
    -- Adapters used to reopen a session in a chat: hydra for sessions the hydra-acp daemon knows, claude otherwise
    adapters = {
        claude = "claude_code",
        hydra = "claude_hydra",
    },
    -- Kill a chat's hydra session when the chat is closed (<C-c>); quitting nvim leaves it running
    kill_hydra_on_close = true,
    -- false skips a mapping
    keymaps = {
        toggle = "<Leader>aa",
        mark_all_read = "<Leader>ar",
        resume = "<Leader>as",
    },
}

M.options = vim.deepcopy(M.defaults)

function M.set(opts)
    M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
    return M.options
end

return M
