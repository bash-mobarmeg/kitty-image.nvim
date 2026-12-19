-- Pixel resampling.  Everything operates on RGBA uint8 buffers (cdata).
--
--   nearest   : genuine nearest-neighbour; every output pixel is an exact copy
--               of one source pixel (no smoothing, no color mixing).
--   bilinear  : bilinear interpolation for enlarging, area averaging for
--               shrinking (alpha-premultiplied, so no dark halos).
--
-- resize() renders straight into a transparent canvas of cw x ch pixels so
-- the result can be sent to Kitty 1:1 (no terminal-side scaling at all).
local ffi = require("ffi")
local utils = require("kitty_image.utils")

local floor, min, max, ceil = math.floor, math.min, math.max, math.ceil

local M = {}

-- Per-destination-pixel source taps.
local function axis(src_n, dst_n)
    local first = ffi.new("int32_t[?]", dst_n)
    local count = ffi.new("int32_t[?]", dst_n)
    local start = ffi.new("int32_t[?]", dst_n)
    local weights = {}
    local ratio = src_n / dst_n

    for i = 0, dst_n - 1 do
        start[i] = #weights

        if ratio > 1 then
            local s0, s1 = i * ratio, (i + 1) * ratio
            local f = floor(s0)
            local l = min(src_n - 1, ceil(s1) - 1)
            local total = 0
            local tmp = {}
            for j = f, l do
                local w = min(j + 1, s1) - max(j, s0)
                if w < 0 then w = 0 end
                tmp[#tmp + 1] = w
                total = total + w
            end
            if total <= 0 then
                tmp, total, l = { 1 }, 1, f
            end
            first[i], count[i] = f, #tmp
            for _, w in ipairs(tmp) do
                weights[#weights + 1] = w / total
            end
        else
            local c = (i + 0.5) * ratio - 0.5
            local j0 = floor(c)
            local frac = c - j0
            if j0 < 0 then
                first[i], count[i] = 0, 1
                weights[#weights + 1] = 1
            elseif j0 + 1 > src_n - 1 then
                first[i], count[i] = src_n - 1, 1
                weights[#weights + 1] = 1
            else
                first[i], count[i] = j0, 2
                weights[#weights + 1] = 1 - frac
                weights[#weights + 1] = frac
            end
        end
    end

    local w = ffi.new("float[?]", max(1, #weights))
    for i = 1, #weights do
        w[i - 1] = weights[i]
    end

    return { first = first, count = count, start = start, w = w }
end

--- Resize `src` (sw x sh) to (tw x th) and place it at (ox, oy) on a new
--- transparent canvas of (cw x ch).  Returns the canvas buffer.
function M.resize(src, sw, sh, tw, th, mode, cw, ch, ox, oy)
    cw, ch, ox, oy = cw or tw, ch or th, ox or 0, oy or 0

    local canvas = ffi.new("uint8_t[?]", cw * ch * 4)

    if tw == sw and th == sh then
        for y = 0, th - 1 do
            ffi.copy(canvas + ((oy + y) * cw + ox) * 4, src + y * sw * 4, tw * 4)
        end
        return canvas
    end

    if mode ~= "bilinear" then
        -- Nearest neighbour: copy whole 32-bit pixels, never blend.
        local s32 = ffi.cast("const uint32_t*", src)
        local d32 = ffi.cast("uint32_t*", canvas)
        local xmap = ffi.new("int32_t[?]", tw)
        for x = 0, tw - 1 do
            xmap[x] = min(sw - 1, floor((x + 0.5) * sw / tw))
        end

        local last_sy, last_row = -1, 0
        for y = 0, th - 1 do
            local sy = min(sh - 1, floor((y + 0.5) * sh / th))
            local drow = (oy + y) * cw + ox
            if sy == last_sy then
                ffi.copy(d32 + drow, d32 + last_row, tw * 4)
            else
                local srow = sy * sw
                for x = 0, tw - 1 do
                    d32[drow + x] = s32[srow + xmap[x]]
                end
                last_sy, last_row = sy, drow
            end
            utils.tick()
        end

        return canvas
    end

    -- Separable bilinear / area filter on premultiplied alpha.
    local hx, vy = axis(sw, tw), axis(sh, th)
    local tmp = ffi.new("uint8_t[?]", tw * sh * 4)

    for y = 0, sh - 1 do
        local srow = y * sw * 4
        for x = 0, tw - 1 do
            local f, c, wi = hx.first[x], hx.count[x], hx.start[x]
            local r, g, b, a = 0, 0, 0, 0
            for k = 0, c - 1 do
                local w = hx.w[wi + k]
                local q = srow + (f + k) * 4
                local sa = src[q + 3]
                local wa = w * sa / 255
                r = r + src[q] * wa
                g = g + src[q + 1] * wa
                b = b + src[q + 2] * wa
                a = a + w * sa
            end
            local o = (y * tw + x) * 4
            tmp[o], tmp[o + 1], tmp[o + 2], tmp[o + 3] = r + 0.5, g + 0.5, b + 0.5, a + 0.5
        end
        utils.tick()
    end

    local acc = ffi.new("double[?]", tw * 4)

    for y = 0, th - 1 do
        ffi.fill(acc, tw * 4 * 8)
        local f, c, wi = vy.first[y], vy.count[y], vy.start[y]

        for k = 0, c - 1 do
            local w = vy.w[wi + k]
            local row = (f + k) * tw * 4
            for i = 0, tw * 4 - 1 do
                acc[i] = acc[i] + w * tmp[row + i]
            end
        end

        local drow = ((oy + y) * cw + ox) * 4
        for x = 0, tw - 1 do
            local i = x * 4
            local a = acc[i + 3]
            local d = drow + i
            if a >= 0.5 then
                local k = 255 / a
                local r, g, b = acc[i] * k + 0.5, acc[i + 1] * k + 0.5, acc[i + 2] * k + 0.5
                canvas[d] = r > 255 and 255 or r
                canvas[d + 1] = g > 255 and 255 or g
                canvas[d + 2] = b > 255 and 255 or b
                canvas[d + 3] = a + 0.5 > 255 and 255 or a + 0.5
            end
        end
        utils.tick()
    end

    return canvas
end

--- Apply an EXIF orientation (1-8). Returns buf, w, h.
function M.orient(src, w, h, o)
    if not o or o <= 1 or o > 8 then
        return src, w, h
    end

    local ow, oh = w, h
    if o >= 5 then
        ow, oh = h, w
    end

    local s32 = ffi.cast("const uint32_t*", src)
    local out = ffi.new("uint8_t[?]", ow * oh * 4)
    local d32 = ffi.cast("uint32_t*", out)

    for dy = 0, oh - 1 do
        for dx = 0, ow - 1 do
            local sx, sy
            if o == 2 then sx, sy = w - 1 - dx, dy
            elseif o == 3 then sx, sy = w - 1 - dx, h - 1 - dy
            elseif o == 4 then sx, sy = dx, h - 1 - dy
            elseif o == 5 then sx, sy = dy, dx
            elseif o == 6 then sx, sy = dy, h - 1 - dx
            elseif o == 7 then sx, sy = w - 1 - dy, h - 1 - dx
            else sx, sy = w - 1 - dy, dx end
            d32[dy * ow + dx] = s32[sy * w + sx]
        end
        utils.tick()
    end

    return out, ow, oh
end

--- Copy a rectangle out of a canvas (used for Kitty tiles).
function M.crop(src, sw, x, y, w, h)
    local out = ffi.new("uint8_t[?]", w * h * 4)
    for row = 0, h - 1 do
        ffi.copy(out + row * w * 4, src + ((y + row) * sw + x) * 4, w * 4)
    end
    return out
end

return M
