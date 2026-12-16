local M = {}

local listeners = {}

function M.on(event, fn)
    local set = listeners[event]
    if not set then
        set = {}
        listeners[event] = set
    end
    set[fn] = true
    return function() set[fn] = nil end
end

function M.emit(event, payload)
    local set = listeners[event]
    if not set then return end
    local snapshot = {}
    for fn in pairs(set) do
        snapshot[#snapshot + 1] = fn
    end
    for _, fn in ipairs(snapshot) do
        local ok, err = pcall(fn, payload)
        if not ok then
            vim.schedule(function()
                vim.notify("ACP event handler error: " .. tostring(err), vim.log.levels.ERROR)
            end)
        end
    end
end

return M
