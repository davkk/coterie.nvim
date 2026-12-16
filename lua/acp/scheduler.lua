local uv = vim.uv or vim.loop

local M = {}

local pending = {}
local order = {}
local timer = nil
local INTERVAL_MS = 25

local function tick()
    timer = nil
    if #order == 0 then return end
    local key = table.remove(order, 1)
    local fn = pending[key]
    pending[key] = nil
    if fn then
        local ok, err = pcall(fn)
        if not ok then
            vim.schedule(function()
                vim.notify("ACP render error: " .. tostring(err), vim.log.levels.ERROR)
            end)
        end
    end
    if #order > 0 then M.arm() end
end

function M.arm()
    if timer then return end
    timer = uv.new_timer()
    if not timer then return end
    timer:start(
        INTERVAL_MS,
        0,
        vim.schedule_wrap(function()
            if timer then
                pcall(timer.stop, timer)
                pcall(timer.close, timer)
                timer = nil
            end
            tick()
        end)
    )
end

function M.defer(key, fn)
    if pending[key] == nil then order[#order + 1] = key end
    pending[key] = fn
    M.arm()
end

return M
