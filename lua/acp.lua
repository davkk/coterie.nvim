local registry = require "acp.registry"

---@class Coterie : Coterie.Registry
local M = {}

for name, fn in pairs(registry) do
    M[name] = fn
end

local RELOADABLE = {
    "acp.machine",
    "acp.render",
    "acp.view",
    "acp.transport",
    "acp.winbar",
}

function M.reload()
    for _, name in ipairs(RELOADABLE) do
        package.loaded[name] = nil
    end
    for _, name in ipairs(RELOADABLE) do
        local ok, err = pcall(require, name)
        if not ok then
            vim.notify("ACP: reload failed: " .. tostring(err), vim.log.levels.ERROR)
            return false
        end
    end
    registry.rerender()
    return true
end

return M
