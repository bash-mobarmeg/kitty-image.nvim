-- Minimal pure Lua TIFF decoder.
-- Supports: strips, 8/16 bit, gray / RGB / palette (+alpha), planar=chunky,
-- compression none / PackBits / Deflate, horizontal predictor.
-- Anything else (LZW, JPEG, tiles, CCITT, ...) raises an error so the caller
-- can fall back to an external backend.
local ffi = require("ffi")
local bit = require("bit")
local inflate = require("kitty_image.inflate")
local utils = require("kitty_image.utils")

local M = {}

function M.decode(data)
    local le
    local sig = data:sub(1, 4)
    if sig == "II*\0" then
        le = true
    elseif sig == "MM\0*" then
        le = false
    else
        error("TIFF: bad signature", 0)
    end

    local function u16(o)
        local a, b = data:byte(o + 1, o + 2)
        if not b then error("TIFF: truncated file", 0) end
        return le and (a + b * 256) or (a * 256 + b)
    end

    local function u32(o)
        local a, b = u16(o), u16(o + 2)
        return le and (a + b * 65536) or (a * 65536 + b)
    end

    local tags = {}
    local ifd = u32(4)
    local n = u16(ifd)

    for i = 0, n - 1 do
        local e = ifd + 2 + i * 12
        local tag, typ, count = u16(e), u16(e + 2), u32(e + 4)
        local size = ({ [1] = 1, [3] = 2, [4] = 4, [6] = 1, [8] = 2, [9] = 4 })[typ]

        if size and count < 1e7 then
            local at = (size * count <= 4) and (e + 8) or u32(e + 8)
            local vals = {}
            for k = 0, count - 1 do
                if size == 1 then
                    vals[k + 1] = data:byte(at + k + 1)
                elseif size == 2 then
                    vals[k + 1] = u16(at + k * 2)
                else
                    vals[k + 1] = u32(at + k * 4)
                end
            end
            tags[tag] = vals
        end
    end

    local function tag1(t, default)
        return tags[t] and tags[t][1] or default
    end

    local W, H = tag1(256), tag1(257)
    local spp = tag1(277, 1)
    local bits = tag1(258, 1)
    local comp = tag1(259, 1)
    local photo = tag1(262)
    local rps = tag1(278, H)
    local predictor = tag1(317, 1)

    if not W or not H or not photo then
        error("TIFF: missing required tags", 0)
    end
    if tags[322] or not tags[273] then
        error("TIFF: tiled images are not supported", 0)
    end
    if tag1(284, 1) ~= 1 then
        error("TIFF: planar layout is not supported", 0)
    end
    if bits ~= 8 and bits ~= 16 then
        error("TIFF: unsupported bit depth " .. tostring(bits), 0)
    end
    if comp ~= 1 and comp ~= 32773 and comp ~= 8 and comp ~= 32946 then
        error("TIFF: unsupported compression " .. tostring(comp), 0)
    end
    if photo > 3 or (photo == 3 and not tags[320]) then
        error("TIFF: unsupported photometric interpretation", 0)
    end

    local bytes_ps = bits / 8
    local rowbytes = W * spp * bytes_ps
    local raw = ffi.new("uint8_t[?]", rowbytes * H)
    local offsets, counts = tags[273], tags[279]
    local pos = 0

    for s = 1, #offsets do
        local rows = math.min(rps, H - (s - 1) * rps)
        local want = rows * rowbytes
        local chunk = data:sub(offsets[s] + 1, offsets[s] + (counts and counts[s] or want))
        local buf, len

        if comp == 1 then
            buf = ffi.cast("const uint8_t*", chunk)
            len = #chunk
        elseif comp == 32773 then
            local out = ffi.new("uint8_t[?]", want + 256)
            local src = ffi.cast("const uint8_t*", chunk)
            local ip, op = 0, 0
            while ip < #chunk and op < want do
                local c = src[ip]
                ip = ip + 1
                if c < 128 then
                    local run = c + 1
                    ffi.copy(out + op, src + ip, run)
                    ip, op = ip + run, op + run
                elseif c > 128 then
                    local run = 257 - c
                    ffi.fill(out + op, run, src[ip])
                    ip, op = ip + 1, op + run
                end
            end
            buf, len = out, op
        else
            buf, len = inflate.inflate(chunk, want)
        end

        len = math.min(len, want)
        ffi.copy(raw + pos, buf, len)

        if predictor == 2 and bits == 8 then
            for r = 0, rows - 1 do
                local base = pos + r * rowbytes
                for i = spp, rowbytes - 1 do
                    raw[base + i] = bit.band(raw[base + i] + raw[base + i - spp], 255)
                end
            end
        elseif predictor ~= 1 and predictor ~= 2 then
            error("TIFF: unsupported predictor", 0)
        end

        pos = pos + want
        utils.tick()
    end

    local pal
    if photo == 3 then
        pal = tags[320]
    end

    local out = ffi.new("uint8_t[?]", W * H * 4)
    local hi = (bits == 16 and le) and 1 or 0

    for y = 0, H - 1 do
        for x = 0, W - 1 do
            local q = y * rowbytes + x * spp * bytes_ps + hi
            local d = (y * W + x) * 4
            local r, g, b, a = 0, 0, 0, 255

            if photo == 2 and spp >= 3 then
                r, g, b = raw[q], raw[q + bytes_ps], raw[q + 2 * bytes_ps]
                if spp >= 4 then a = raw[q + 3 * bytes_ps] end
            elseif photo == 3 then
                local idx = raw[q - hi] + (bits == 16 and raw[q - hi + 1] * 256 or 0)
                if bits == 16 then idx = le and idx or (raw[q - hi] * 256 + raw[q - hi + 1]) end
                local cnt = #pal / 3
                r = math.floor((pal[idx + 1] or 0) / 256)
                g = math.floor((pal[idx + 1 + cnt] or 0) / 256)
                b = math.floor((pal[idx + 1 + 2 * cnt] or 0) / 256)
            else
                local v = raw[q]
                if photo == 0 then v = 255 - v end
                r, g, b = v, v, v
                if spp >= 2 then a = raw[q + bytes_ps] end
            end

            out[d], out[d + 1], out[d + 2], out[d + 3] = r, g, b, a
        end
        utils.tick()
    end

    return { w = W, h = H, buf = out }
end

return M
