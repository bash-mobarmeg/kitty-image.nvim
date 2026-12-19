-- Pure Lua GIF decoder with full animation support.
-- Frames are fully composited (disposal methods honoured) RGBA canvases.
local ffi = require("ffi")
local bit = require("bit")
local utils = require("kitty_image.utils")

local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift

local M = {}

local INTERLACE_PASSES = { { 0, 8 }, { 4, 8 }, { 2, 4 }, { 1, 2 } }

local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    return a + b * 256
end

-- LZW-decompress `data` (concatenated sub-blocks) into `count` palette indices.
local prefix = ffi.new("uint16_t[4096]")
local suffix = ffi.new("uint8_t[4096]")
local first = ffi.new("uint8_t[4096]")
local length = ffi.new("uint16_t[4097]")

local function lzw(data, min_size, count)
    local src = ffi.cast("const uint8_t*", data)
    local srclen = #data
    local out = ffi.new("uint8_t[?]", count)

    if min_size < 1 or min_size > 11 then
        error("GIF: bad LZW code size", 0)
    end

    local clear = lshift(1, min_size)
    local eoi = clear + 1

    for c = 0, clear - 1 do
        suffix[c] = c
        first[c] = c
        length[c] = 1
        prefix[c] = 0
    end

    local size = min_size + 1
    local nxt = eoi + 1
    local prev = -1
    local bitbuf, bitcnt, ip = 0, 0, 0
    local pos = 0

    while pos < count do
        while bitcnt < size do
            if ip >= srclen then
                return out
            end
            bitbuf = bor(bitbuf, lshift(src[ip], bitcnt))
            ip = ip + 1
            bitcnt = bitcnt + 8
        end

        local code = band(bitbuf, lshift(1, size) - 1)
        bitbuf = rshift(bitbuf, size)
        bitcnt = bitcnt - size

        if code == clear then
            size = min_size + 1
            nxt = eoi + 1
            prev = -1
        elseif code == eoi then
            break
        else
            if prev >= 0 then
                if code > nxt then
                    error("GIF: corrupt LZW data", 0)
                end
                if nxt < 4096 then
                    prefix[nxt] = prev
                    suffix[nxt] = code < nxt and first[code] or first[prev]
                    first[nxt] = first[prev]
                    length[nxt] = length[prev] + 1
                    nxt = nxt + 1
                    if nxt == lshift(1, size) and size < 12 then
                        size = size + 1
                    end
                end
            elseif code >= clear then
                error("GIF: corrupt LZW data", 0)
            end

            if code < nxt then
                local len = length[code]
                local p = pos + len - 1
                local c = code
                for _ = 1, len do
                    if p < count then
                        out[p] = suffix[c]
                    end
                    c = prefix[c]
                    p = p - 1
                end
                pos = pos + len
                prev = code
            else
                error("GIF: corrupt LZW data", 0)
            end

            utils.tick()
        end
    end

    return out
end

--- opts.max_frames / opts.max_bytes limit animation memory.
function M.decode(data, opts)
    opts = opts or {}
    local max_frames = opts.max_frames or 200
    local max_bytes = opts.max_bytes or 256 * 1024 * 1024

    if data:sub(1, 3) ~= "GIF" then
        error("GIF: bad signature", 0)
    end

    local W, H = u16(data, 7), u16(data, 9)
    if W < 1 or H < 1 then
        error("GIF: bad dimensions", 0)
    end

    local flags = data:byte(11)
    local pos = 14
    local gct

    if band(flags, 0x80) ~= 0 then
        local n = lshift(1, band(flags, 7) + 1)
        gct = data:sub(pos, pos + n * 3 - 1)
        pos = pos + n * 3
    end

    local canvas = ffi.new("uint8_t[?]", W * H * 4)
    local frames = {}
    local gce = { delay = 100, transparent = nil, disposal = 0 }
    local truncated = false
    local frame_bytes = W * H * 4

    while pos <= #data do
        local block = data:byte(pos)

        if block == 0x21 then
            local label = data:byte(pos + 1)
            pos = pos + 2

            if label == 0xF9 then
                local f = data:byte(pos + 1)
                gce = {
                    disposal = band(rshift(f, 2), 7),
                    delay = u16(data, pos + 2) * 10,
                    transparent = band(f, 1) ~= 0 and data:byte(pos + 4) or nil,
                }
            end

            -- Skip sub-blocks.
            while pos <= #data do
                local n = data:byte(pos)
                pos = pos + 1 + (n or 0)
                if n == 0 or not n then
                    break
                end
            end
        elseif block == 0x2C then
            local ix, iy = u16(data, pos + 1), u16(data, pos + 3)
            local iw, ih = u16(data, pos + 5), u16(data, pos + 7)
            local lf = data:byte(pos + 9)
            pos = pos + 10

            local ct = gct
            if band(lf, 0x80) ~= 0 then
                local n = lshift(1, band(lf, 7) + 1)
                ct = data:sub(pos, pos + n * 3 - 1)
                pos = pos + n * 3
            end

            local min_size = data:byte(pos)
            pos = pos + 1

            local parts = {}
            while pos <= #data do
                local n = data:byte(pos)
                pos = pos + 1
                if not n or n == 0 then
                    break
                end
                parts[#parts + 1] = data:sub(pos, pos + n - 1)
                pos = pos + n
            end

            if #frames >= max_frames or (#frames + 1) * frame_bytes > max_bytes then
                truncated = true
                break
            end

            if iw > 0 and ih > 0 and ct then
                local ok, indices = pcall(lzw, table.concat(parts), min_size, iw * ih)
                if not ok then
                    if #frames == 0 then
                        error(indices, 0)
                    end
                    truncated = true
                    break
                end

                -- Save canvas for disposal method 3.
                local backup
                if gce.disposal == 3 then
                    backup = ffi.new("uint8_t[?]", W * H * 4)
                    ffi.copy(backup, canvas, W * H * 4)
                end

                local rows
                if band(lf, 0x40) ~= 0 then
                    rows = {}
                    local n = 0
                    for _, ps in ipairs(INTERLACE_PASSES) do
                        for y = ps[1], ih - 1, ps[2] do
                            rows[n] = y
                            n = n + 1
                        end
                    end
                end

                local ctb = ffi.new("uint8_t[768]")
                for i = 1, math.min(#ct, 768) do
                    ctb[i - 1] = ct:byte(i)
                end
                local tindex = gce.transparent

                for row = 0, ih - 1 do
                    local y = iy + (rows and rows[row] or row)
                    if y < H then
                        for x = 0, iw - 1 do
                            local px = ix + x
                            if px < W then
                                local idx = indices[row * iw + x]
                                if idx ~= tindex then
                                    local d = (y * W + px) * 4
                                    canvas[d] = ctb[idx * 3]
                                    canvas[d + 1] = ctb[idx * 3 + 1]
                                    canvas[d + 2] = ctb[idx * 3 + 2]
                                    canvas[d + 3] = 255
                                end
                            end
                        end
                    end
                    utils.tick()
                end

                local snapshot = ffi.new("uint8_t[?]", W * H * 4)
                ffi.copy(snapshot, canvas, W * H * 4)

                local delay = gce.delay
                if delay <= 10 then
                    delay = 100 -- browsers treat 0/10ms delays as 100ms
                end
                frames[#frames + 1] = { buf = snapshot, delay = delay }

                -- Apply disposal for the next frame.
                if gce.disposal == 2 then
                    for row = 0, ih - 1 do
                        local y = iy + row
                        if y < H then
                            local x0 = math.min(ix, W)
                            local x1 = math.min(ix + iw, W)
                            if x1 > x0 then
                                ffi.fill(canvas + (y * W + x0) * 4, (x1 - x0) * 4, 0)
                            end
                        end
                    end
                elseif gce.disposal == 3 and backup then
                    ffi.copy(canvas, backup, W * H * 4)
                end
            end

            gce = { delay = 100, transparent = nil, disposal = 0 }
        elseif block == 0x3B or not block then
            break
        else
            pos = pos + 1
        end
    end

    if #frames == 0 then
        error("GIF: no decodable frames", 0)
    end

    local img = { w = W, h = H, buf = frames[1].buf, truncated = truncated }
    if #frames > 1 then
        img.frames = frames
    end

    return img
end

return M
