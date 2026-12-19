-- Pure Lua PNG decoder (all color types, bit depths 1-16, Adam7, tRNS).
-- Output: RGBA, 8 bits per channel.
local ffi = require("ffi")
local bit = require("bit")
local inflate = require("kitty_image.inflate")
local utils = require("kitty_image.utils")

local band, rshift, lshift = bit.band, bit.rshift, bit.lshift

local M = {}

local SIGNATURE = "\137PNG\r\n\26\n"

local CHANNELS = { [0] = 1, [2] = 3, [3] = 1, [4] = 2, [6] = 4 }

local ADAM7 = {
    { 0, 0, 8, 8 }, { 4, 0, 8, 8 }, { 0, 4, 4, 8 }, { 2, 0, 4, 4 },
    { 0, 2, 2, 4 }, { 1, 0, 2, 2 }, { 0, 1, 1, 2 },
}

local function be32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
end

function M.size(data)
    if data:sub(1, 8) ~= SIGNATURE then
        return nil
    end
    return be32(data, 17), be32(data, 21)
end

local function unfilter(raw, off, rowbytes, rows, bpp)
    local stride = rowbytes + 1

    for y = 0, rows - 1 do
        local r = off + y * stride
        local ft = raw[r]
        local p = r + 1
        local prev = p - stride

        if ft == 1 then
            for i = bpp, rowbytes - 1 do
                raw[p + i] = band(raw[p + i] + raw[p + i - bpp], 255)
            end
        elseif ft == 2 then
            if y > 0 then
                for i = 0, rowbytes - 1 do
                    raw[p + i] = band(raw[p + i] + raw[prev + i], 255)
                end
            end
        elseif ft == 3 then
            for i = 0, rowbytes - 1 do
                local a = i >= bpp and raw[p + i - bpp] or 0
                local b = y > 0 and raw[prev + i] or 0
                raw[p + i] = band(raw[p + i] + rshift(a + b, 1), 255)
            end
        elseif ft == 4 then
            for i = 0, rowbytes - 1 do
                local a = i >= bpp and raw[p + i - bpp] or 0
                local b = y > 0 and raw[prev + i] or 0
                local c = (i >= bpp and y > 0) and raw[prev + i - bpp] or 0
                local pa = math.abs(b - c)
                local pb = math.abs(a - c)
                local pc = math.abs(a + b - 2 * c)
                local pr
                if pa <= pb and pa <= pc then
                    pr = a
                elseif pb <= pc then
                    pr = b
                else
                    pr = c
                end
                raw[p + i] = band(raw[p + i] + pr, 255)
            end
        elseif ft ~= 0 then
            error("PNG: bad filter type " .. ft, 0)
        end

        utils.tick()
    end
end

function M.decode(data)
    if data:sub(1, 8) ~= SIGNATURE then
        error("PNG: bad signature", 0)
    end

    local pos = 9
    local w, h, depth, ctype, interlace
    local palette, trns
    local idat = {}

    while pos + 7 <= #data do
        local len = be32(data, pos)
        local typ = data:sub(pos + 4, pos + 7)
        local body = pos + 8

        if typ == "IHDR" then
            w, h = be32(data, body), be32(data, body + 4)
            depth, ctype = data:byte(body + 8, body + 9)
            interlace = data:byte(body + 12)
        elseif typ == "PLTE" then
            palette = data:sub(body, body + len - 1)
        elseif typ == "tRNS" then
            trns = data:sub(body, body + len - 1)
        elseif typ == "IDAT" then
            idat[#idat + 1] = data:sub(body, body + len - 1)
        elseif typ == "IEND" then
            break
        end

        pos = body + len + 4
    end

    if not w or not CHANNELS[ctype] then
        error("PNG: missing or invalid IHDR", 0)
    end
    if w < 1 or h < 1 or w * h > 400e6 then
        error("PNG: unreasonable image size", 0)
    end
    if #idat == 0 then
        error("PNG: no image data", 0)
    end

    local channels = CHANNELS[ctype]
    local bits_pp = channels * depth
    local bpp = math.max(1, bits_pp / 8)
    bpp = math.floor(bpp)

    local passes = interlace == 1 and ADAM7 or { { 0, 0, 1, 1 } }

    -- Pass geometry and total expected size.
    local geo, total = {}, 0
    for i, ps in ipairs(passes) do
        local pw = math.ceil((w - ps[1]) / ps[3])
        local ph = math.ceil((h - ps[2]) / ps[4])
        local rb = math.ceil(pw * bits_pp / 8)
        geo[i] = { pw = pw, ph = ph, rb = rb, off = total }
        if pw > 0 and ph > 0 then
            total = total + (rb + 1) * ph
        end
    end

    local raw, raw_len = inflate.inflate(table.concat(idat), total)
    if raw_len < total then
        -- Damaged stream: the rest stays zero (rendered as a partial image).
        local bigger = ffi.new("uint8_t[?]", total)
        ffi.copy(bigger, raw, raw_len)
        raw = bigger
    end

    -- Palette / transparency lookup.
    local pal_r, pal_g, pal_b, pal_a = {}, {}, {}, {}
    if ctype == 3 then
        if not palette then
            error("PNG: missing palette", 0)
        end
        for i = 0, math.floor(#palette / 3) - 1 do
            pal_r[i], pal_g[i], pal_b[i] = palette:byte(i * 3 + 1, i * 3 + 3)
            pal_a[i] = trns and trns:byte(i + 1) or 255
        end
    end

    local tg, tr, tgg, tb
    if trns and ctype == 0 and #trns >= 2 then
        tg = trns:byte(1) * 256 + trns:byte(2)
    elseif trns and ctype == 2 and #trns >= 6 then
        tr = trns:byte(1) * 256 + trns:byte(2)
        tgg = trns:byte(3) * 256 + trns:byte(4)
        tb = trns:byte(5) * 256 + trns:byte(6)
    end

    local out = ffi.new("uint8_t[?]", w * h * 4)
    local mask = lshift(1, depth) - 1

    local function sample(rp, i)
        -- Sample i of a packed (depth < 8) row.
        local bitpos = i * depth
        local byte = raw[rp + rshift(bitpos, 3)]
        return band(rshift(byte, 8 - depth - band(bitpos, 7)), mask)
    end

    for pi, ps in ipairs(passes) do
        local g = geo[pi]
        if g.pw > 0 and g.ph > 0 then
            unfilter(raw, g.off, g.rb, g.ph, bpp)

            for row = 0, g.ph - 1 do
                local rp = g.off + row * (g.rb + 1) + 1
                local y = ps[2] + row * ps[4]
                local dbase = (y * w + ps[1]) * 4
                local dstep = ps[3] * 4

                for i = 0, g.pw - 1 do
                    local d = dbase + i * dstep
                    local r, gg, b, a

                    if ctype == 6 then
                        if depth == 8 then
                            local q = rp + i * 4
                            r, gg, b, a = raw[q], raw[q + 1], raw[q + 2], raw[q + 3]
                        else
                            local q = rp + i * 8
                            r, gg, b, a = raw[q], raw[q + 2], raw[q + 4], raw[q + 6]
                        end
                    elseif ctype == 2 then
                        if depth == 8 then
                            local q = rp + i * 3
                            r, gg, b = raw[q], raw[q + 1], raw[q + 2]
                            a = 255
                            if tr and r == tr and gg == tgg and b == tb then
                                a = 0
                            end
                        else
                            local q = rp + i * 6
                            r, gg, b = raw[q], raw[q + 2], raw[q + 4]
                            a = 255
                            if tr and raw[q] * 256 + raw[q + 1] == tr
                                and raw[q + 2] * 256 + raw[q + 3] == tgg
                                and raw[q + 4] * 256 + raw[q + 5] == tb then
                                a = 0
                            end
                        end
                    elseif ctype == 3 then
                        local idx
                        if depth == 8 then
                            idx = raw[rp + i]
                        else
                            idx = sample(rp, i)
                        end
                        r, gg, b, a = pal_r[idx] or 0, pal_g[idx] or 0, pal_b[idx] or 0, pal_a[idx] or 255
                    elseif ctype == 0 then
                        local v, rawv
                        if depth == 8 then
                            v = raw[rp + i]
                            rawv = v
                        elseif depth == 16 then
                            v = raw[rp + i * 2]
                            rawv = v * 256 + raw[rp + i * 2 + 1]
                        else
                            rawv = sample(rp, i)
                            v = math.floor(rawv * 255 / mask + 0.5)
                        end
                        r, gg, b = v, v, v
                        a = (tg and rawv == tg) and 0 or 255
                    else -- 4: gray + alpha
                        if depth == 8 then
                            r = raw[rp + i * 2]
                            a = raw[rp + i * 2 + 1]
                        else
                            r = raw[rp + i * 4]
                            a = raw[rp + i * 4 + 2]
                        end
                        gg, b = r, r
                    end

                    out[d], out[d + 1], out[d + 2], out[d + 3] = r, gg, b, a
                end

                utils.tick()
            end
        end
    end

    return { w = w, h = h, buf = out }
end

return M
