-- Pure Lua BMP / DIB decoder (1/4/8/16/24/32 bpp, RLE4/RLE8, bitfields).
-- Also used by the ICO decoder for DIB payloads.
local ffi = require("ffi")
local bit = require("bit")
local utils = require("kitty_image.utils")

local band, rshift, lshift = bit.band, bit.rshift, bit.lshift

local M = {}

local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    return a + b * 256
end

local function u32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return ((d * 256 + c) * 256 + b) * 256 + a
end

local function s32(s, i)
    local v = u32(s, i)
    if v >= 0x80000000 then
        v = v - 0x100000000
    end
    return v
end

local function mask_info(mask)
    if mask == 0 then
        return 0, 0
    end
    local shift = 0
    while band(rshift(mask, shift), 1) == 0 do
        shift = shift + 1
    end
    local bits = 0
    while band(rshift(mask, shift + bits), 1) == 1 do
        bits = bits + 1
    end
    return shift, bits
end

local function expand(v, bits)
    if bits == 0 then return 255 end
    if bits == 8 then return v end
    return math.floor(v * 255 / (lshift(1, bits) - 1) + 0.5)
end

-- `offset` is the 0-based position of the DIB header. `ico` = icon semantics
-- (height covers XOR bitmap + AND mask).  `pixel_offset` is only used for BMP.
function M.decode_dib(data, offset, ico, pixel_offset)
    local o = offset + 1 -- 1-based
    local hsize = u32(data, o)
    local w, h, bpp, comp, ncolors
    local pal_entry = 4

    if hsize == 12 then
        w, h, bpp = u16(data, o + 4), u16(data, o + 6), u16(data, o + 10)
        comp, ncolors = 0, 0
        pal_entry = 3
    elseif hsize >= 40 then
        w, h = s32(data, o + 4), s32(data, o + 8)
        bpp, comp = u16(data, o + 14), u32(data, o + 16)
        ncolors = u32(data, o + 32)
    else
        error("BMP: unsupported header size " .. hsize, 0)
    end

    local top_down = h < 0
    h = math.abs(h)
    if ico then
        h = math.floor(h / 2)
    end

    if w < 1 or h < 1 or w * h > 400e6 then
        error("BMP: bad dimensions", 0)
    end
    if comp ~= 0 and comp ~= 1 and comp ~= 2 and comp ~= 3 and comp ~= 6 then
        error("BMP: unsupported compression " .. comp, 0)
    end

    local mr, mg, mb, ma = 0, 0, 0, 0
    local cursor = o + hsize

    if comp == 3 or comp == 6 then
        if hsize == 40 then
            mr, mg, mb = u32(data, cursor), u32(data, cursor + 4), u32(data, cursor + 8)
            cursor = cursor + 12
            if comp == 6 then
                ma = u32(data, cursor)
                cursor = cursor + 4
            end
        else
            mr, mg, mb = u32(data, o + 40), u32(data, o + 44), u32(data, o + 48)
            if hsize >= 56 then
                ma = u32(data, o + 52)
            end
        end
    elseif bpp == 16 then
        mr, mg, mb = 0x7C00, 0x03E0, 0x001F
    elseif bpp == 32 then
        mr, mg, mb = 0x00FF0000, 0x0000FF00, 0x000000FF
    end

    local pal_r, pal_g, pal_b = {}, {}, {}
    if bpp <= 8 then
        local n = ncolors > 0 and ncolors or lshift(1, bpp)
        n = math.min(n, lshift(1, bpp))
        for i = 0, n - 1 do
            local q = cursor + i * pal_entry
            pal_b[i], pal_g[i], pal_r[i] = data:byte(q, q + 2)
        end
        cursor = cursor + n * pal_entry
    end

    local px = pixel_offset and (pixel_offset + 1) or cursor
    local out = ffi.new("uint8_t[?]", w * h * 4)
    local src = ffi.cast("const uint8_t*", data)
    local base = px - 1

    -- Convert indices (for paletted / RLE) or direct color.
    local indices
    if comp == 1 or comp == 2 then
        indices = ffi.new("uint8_t[?]", w * h)
        local x, y, p = 0, 0, base
        local len = #data
        while p + 1 < len and y < h do
            local a, b = src[p], src[p + 1]
            p = p + 2
            if a > 0 then
                for i = 0, a - 1 do
                    local v = b
                    if comp == 2 then
                        v = (i % 2 == 0) and rshift(b, 4) or band(b, 15)
                    end
                    if x < w then indices[y * w + x] = v end
                    x = x + 1
                end
            elseif b == 0 then
                x, y = 0, y + 1
            elseif b == 1 then
                break
            elseif b == 2 then
                x, y = x + src[p], y + src[p + 1]
                p = p + 2
            else
                for i = 0, b - 1 do
                    local v
                    if comp == 1 then
                        v = src[p + i]
                    else
                        local byte = src[p + rshift(i, 1)]
                        v = (i % 2 == 0) and rshift(byte, 4) or band(byte, 15)
                    end
                    if x < w then indices[y * w + x] = v end
                    x = x + 1
                end
                local nbytes = comp == 1 and b or math.ceil(b / 2)
                p = p + nbytes + (nbytes % 2)
            end
            utils.tick()
        end
    end

    local stride = math.floor((w * bpp + 31) / 32) * 4
    local rs, rb = mask_info(mr)
    local gs, gb = mask_info(mg)
    local bs, bb = mask_info(mb)
    local as, ab = mask_info(ma)
    local any_alpha = false

    for y = 0, h - 1 do
        local sy = top_down and y or (h - 1 - y)
        local rp = base + sy * stride
        local d = y * w * 4

        for x = 0, w - 1 do
            local r, g, b, a = 0, 0, 0, 255

            if indices then
                local idx = indices[y * w + x]
                r, g, b = pal_r[idx] or 0, pal_g[idx] or 0, pal_b[idx] or 0
            elseif bpp <= 8 then
                local bitpos = x * bpp
                local byte = src[rp + rshift(bitpos, 3)]
                local idx = band(rshift(byte, 8 - bpp - band(bitpos, 7)), lshift(1, bpp) - 1)
                r, g, b = pal_r[idx] or 0, pal_g[idx] or 0, pal_b[idx] or 0
            elseif bpp == 24 then
                local q = rp + x * 3
                b, g, r = src[q], src[q + 1], src[q + 2]
            else
                local v
                if bpp == 16 then
                    local q = rp + x * 2
                    v = src[q] + src[q + 1] * 256
                elseif bpp == 32 then
                    local q = rp + x * 4
                    v = src[q] + src[q + 1] * 256 + src[q + 2] * 65536 + src[q + 3] * 16777216
                else
                    error("BMP: unsupported bit depth " .. bpp, 0)
                end
                r = expand(band(rshift(v, rs), lshift(1, rb) - 1), rb)
                g = expand(band(rshift(v, gs), lshift(1, gb) - 1), gb)
                b = expand(band(rshift(v, bs), lshift(1, bb) - 1), bb)
                if ab > 0 then
                    a = expand(band(rshift(v, as), lshift(1, ab) - 1), ab)
                elseif bpp == 32 and comp == 0 then
                    a = rshift(v, 24)
                end
                if a ~= 0 then
                    any_alpha = true
                end
            end

            out[d], out[d + 1], out[d + 2], out[d + 3] = r, g, b, a
            d = d + 4
        end

        utils.tick()
    end

    -- 32 bpp BI_RGB files with an all-zero alpha channel are really opaque.
    if bpp == 32 and not any_alpha and not ico then
        for i = 3, w * h * 4 - 1, 4 do
            out[i] = 255
        end
    end

    -- ICO: 1-bpp AND mask follows the XOR bitmap.
    if ico and bpp < 32 then
        local mask_stride = math.floor((w + 31) / 32) * 4
        local mask_base = base + stride * h
        for y = 0, h - 1 do
            local sy = top_down and y or (h - 1 - y)
            for x = 0, w - 1 do
                local byte = src[mask_base + sy * mask_stride + rshift(x, 3)]
                if band(rshift(byte, 7 - band(x, 7)), 1) == 1 then
                    out[(y * w + x) * 4 + 3] = 0
                end
            end
        end
    elseif ico and bpp == 32 and not any_alpha then
        for i = 3, w * h * 4 - 1, 4 do
            out[i] = 255
        end
    end

    return { w = w, h = h, buf = out }
end

function M.decode(data)
    if data:sub(1, 2) ~= "BM" or #data < 26 then
        error("BMP: bad signature", 0)
    end
    return M.decode_dib(data, 14, false, u32(data, 11))
end

return M
