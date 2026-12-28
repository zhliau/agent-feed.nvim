local M = {}

M.defaults = {
    -- One entry per Claude config folder. A session reopens through its own account's adapters: hydra when the
    -- hydra-acp daemon knows it, claude otherwise. Leave out an adapter the account doesn't have.
    accounts = {
        { name = "claude", dir = "~/.claude", adapters = { claude = "claude_code", hydra = "claude_hydra" } },
    },
    -- Where local LLM runs and other jobs write their files (see "Jobs" in the README)
    jobs_dir = (vim.env.XDG_STATE_HOME or "~/.local/state") .. "/agent-feed/jobs",
    poll_ms = 2000,
    -- Kill a chat's hydra session when the chat is closed (<C-c>); quitting nvim leaves it running
    kill_hydra_on_close = true,
    -- false skips a mapping
    keymaps = {
        toggle = "<Leader>aa",
        mark_all_read = "<Leader>ar",
        resume = "<Leader>as",
    },
}

function M.set(opts)
    local options = vim.tbl_deep_extend("force", M.defaults, opts or {})
    -- tbl_deep_extend keeps references to the entries of a list
    options.accounts = vim.deepcopy(options.accounts)
    if type(options.accounts) ~= "table" or #options.accounts == 0 then
        error("agent_feed: accounts must list at least one account")
    end
    for i, account in ipairs(options.accounts) do
        for _, field in ipairs({ "name", "dir" }) do
            if type(account[field]) ~= "string" or account[field] == "" then
                error(("agent_feed: accounts[%d] needs a %s"):format(i, field))
            end
        end
        account.dir = vim.fn.expand(account.dir):gsub("(.)/+$", "%1")
        account.adapters = account.adapters or {}
    end
    M.options = options
    return M.options
end

M.set()

return M
