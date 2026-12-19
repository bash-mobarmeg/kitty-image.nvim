-- Run heavy work in a coroutine, yielding to Neovim's event loop regularly
-- (see utils.tick/utils.check) so the editor never blocks.
local utils = require("kitty_image.utils")

local M = {}

--- fn() runs in a coroutine; cb(result, err) receives its return values.
--- Returns a handle with :cancel().
function M.run(fn, cb)
    local co = coroutine.create(fn)
    local handle = { cancelled = false }

    function handle.cancel()
        handle.cancelled = true
    end

    local function step()
        if handle.cancelled then
            return
        end

        utils.reset_slice()
        local ok, a, b = coroutine.resume(co)

        if handle.cancelled then
            return
        end

        if not ok then
            cb(nil, tostring(a))
        elseif coroutine.status(co) == "dead" then
            cb(a, b)
        elseif vim and vim.defer_fn then
            vim.defer_fn(step, 1)
        else
            step()
        end
    end

    step()

    return handle
end

return M
