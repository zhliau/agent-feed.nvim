-- Adapter builders for codecompanion's `adapters.acp` table.
local M = {}

-- The claude_code adapter run through the hydra-acp daemon, so the session outlives the nvim that started it.
-- `agent` is the agent name in ~/.hydra-acp/config.json; `extend` is merged over the adapter.
function M.claude_hydra(opts)
    opts = opts or {}
    return require("codecompanion.adapters").extend(
        "claude_code",
        vim.tbl_deep_extend("force", {
            name = "claude_hydra",
            formatted_name = "Claude Code (hydra)",
            commands = {
                default = { "hydra-acp", "launch", opts.agent or "claude" },
            },
        }, opts.extend or {})
    )
end

return M
