-- ICO / CUR decoder: picks the largest, highest-quality entry.
local png = require("kitty_image.decode.png")
local bmp = require("kitty_image.decode.bmp")

local M = {}

local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    return a + b * 256
end

local function u32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return ((d * 256 + c) * 256 + b) * 256 + a
end

function M.decode(data)
    if #data < 22 or u16(data, 1) ~= 0 or (u16(data, 3) ~= 1 and u16(data, 3) ~= 2) then
        error("ICO: bad header", 0)
    end

    local count = u16(data, 5)
    local best, best_score

    for i = 0, count - 1 do
        local q = 7 + i * 16
        local w, h = data:byte(q), data:byte(q + 1)
        w = w == 0 and 256 or w
        h = h == 0 and 256 or h
        local bpp = u16(data, q + 6)
        local size, off = u32(data, q + 8), u32(data, q + 12)
        local score = w * h * 100 + bpp

        if off + size <= #data and (not best_score or score > best_score) then
            best = { off = off, size = size }
            best_score = score
        end
    end

    if not best then
        error("ICO: no usable image entries", 0)
    end

    local payload = data:sub(best.off + 1, best.off + best.size)

    if payload:sub(1, 8) == "\137PNG\r\n\26\n" then
        return png.decode(payload)
    end

    return bmp.decode_dib(payload, 0, true)
end

return M
