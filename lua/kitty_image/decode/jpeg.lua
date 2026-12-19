-- Pure Lua JPEG decoder: baseline + progressive Huffman, 8-bit, any chroma
-- subsampling, restart intervals, grayscale / YCbCr / RGB / Adobe CMYK+YCCK,
-- EXIF orientation.  Output: RGBA, 8 bits per channel.
local ffi = require("ffi")
local bit = require("bit")
local utils = require("kitty_image.utils")

local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift
local floor = math.floor

local M = {}

local ZZ = { [0] = 0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19,
    26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50,
    43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53,
    60, 61, 54, 47, 55, 62, 63 }

-- Huffman lookup table: indexed by the next 16 bits, entry = length*256+symbol.
local function build_huffman(counts, symbols)
    local tbl = ffi.new("uint16_t[65536]")
    local code, k = 0, 0

    for len = 1, 16 do
        for _ = 1, counts[len] do
            local sym = symbols[k]
            k = k + 1
            local base = lshift(code, 16 - len)
            local n = lshift(1, 16 - len)
            if base + n > 65536 then
                error("JPEG: bad Huffman table", 0)
            end
            local entry = len * 256 + sym
            for i = base, base + n - 1 do
                tbl[i] = entry
            end
            code = code + 1
        end
        code = lshift(code, 1)
    end

    return tbl
end

-- Floating point 8x8 inverse DCT (same factorisation as stb_image).
local C0541, C1847, C0765 = 0.5411961, -1.847759065, 0.765366865
local C1175, C0298, C2053 = 1.175875602, 0.298631336, 2.053119869
local C3072, C1501, C0899 = 3.072711026, 1.501321110, -0.899976223
local C2562, C1961, C0390 = -2.562915447, -1.961570560, -0.390180644

local function idct_block(coef, off, qt, plane, poff, stride, tmp)
    for i = 0, 7 do
        local s0 = coef[off + i] * qt[i]
        local s1 = coef[off + 8 + i] * qt[8 + i]
        local s2 = coef[off + 16 + i] * qt[16 + i]
        local s3 = coef[off + 24 + i] * qt[24 + i]
        local s4 = coef[off + 32 + i] * qt[32 + i]
        local s5 = coef[off + 40 + i] * qt[40 + i]
        local s6 = coef[off + 48 + i] * qt[48 + i]
        local s7 = coef[off + 56 + i] * qt[56 + i]

        local p1 = (s2 + s6) * C0541
        local t2 = p1 + s6 * C1847
        local t3 = p1 + s2 * C0765
        local x0 = (s0 + s4) + t3
        local x3 = (s0 + s4) - t3
        local x1 = (s0 - s4) + t2
        local x2 = (s0 - s4) - t2

        local a0, a1, a2, a3 = s7, s5, s3, s1
        local q3 = a0 + a2
        local q4 = a1 + a3
        local q1 = a0 + a3
        local q2 = a1 + a2
        local q5 = (q3 + q4) * C1175
        a0 = a0 * C0298
        a1 = a1 * C2053
        a2 = a2 * C3072
        a3 = a3 * C1501
        q1 = q5 + q1 * C0899
        q2 = q5 + q2 * C2562
        q3 = q3 * C1961
        q4 = q4 * C0390
        a3 = a3 + q1 + q4
        a2 = a2 + q2 + q3
        a1 = a1 + q2 + q4
        a0 = a0 + q1 + q3

        tmp[i] = x0 + a3
        tmp[56 + i] = x0 - a3
        tmp[8 + i] = x1 + a2
        tmp[48 + i] = x1 - a2
        tmp[16 + i] = x2 + a1
        tmp[40 + i] = x2 - a1
        tmp[24 + i] = x3 + a0
        tmp[32 + i] = x3 - a0
    end

    for r = 0, 7 do
        local b = r * 8
        local s0, s1, s2, s3 = tmp[b], tmp[b + 1], tmp[b + 2], tmp[b + 3]
        local s4, s5, s6, s7 = tmp[b + 4], tmp[b + 5], tmp[b + 6], tmp[b + 7]

        local p1 = (s2 + s6) * C0541
        local t2 = p1 + s6 * C1847
        local t3 = p1 + s2 * C0765
        local x0 = (s0 + s4) + t3
        local x3 = (s0 + s4) - t3
        local x1 = (s0 - s4) + t2
        local x2 = (s0 - s4) - t2

        local a0, a1, a2, a3 = s7, s5, s3, s1
        local q3 = a0 + a2
        local q4 = a1 + a3
        local q1 = a0 + a3
        local q2 = a1 + a2
        local q5 = (q3 + q4) * C1175
        a0 = a0 * C0298
        a1 = a1 * C2053
        a2 = a2 * C3072
        a3 = a3 * C1501
        q1 = q5 + q1 * C0899
        q2 = q5 + q2 * C2562
        q3 = q3 * C1961
        q4 = q4 * C0390
        a3 = a3 + q1 + q4
        a2 = a2 + q2 + q3
        a1 = a1 + q2 + q4
        a0 = a0 + q1 + q3

        local o = poff + r * stride
        local v
        v = (x0 + a3) * 0.125 + 128.5; plane[o] = v < 0 and 0 or (v > 255 and 255 or v)
        v = (x1 + a2) * 0.125 + 128.5; plane[o + 1] = v < 0 and 0 or (v > 255 and 255 or v)
        v = (x2 + a1) * 0.125 + 128.5; plane[o + 2] = v < 0 and 0 or (v > 255 and 255 or v)
        v = (x3 + a0) * 0.125 + 128.5; plane[o + 3] = v < 0 and 0 or (v > 255 and 255 or v)
        v = (x3 - a0) * 0.125 + 128.5; plane[o + 4] = v < 0 and 0 or (v > 255 and 255 or v)
        v = (x2 - a1) * 0.125 + 128.5; plane[o + 5] = v < 0 and 0 or (v > 255 and 255 or v)
        v = (x1 - a2) * 0.125 + 128.5; plane[o + 6] = v < 0 and 0 or (v > 255 and 255 or v)
        v = (x0 - a3) * 0.125 + 128.5; plane[o + 7] = v < 0 and 0 or (v > 255 and 255 or v)
    end
end

local function parse_exif_orientation(src, s, e)
    -- "Exif\0\0" + TIFF header
    if e - s < 14 or src[s] ~= 69 or src[s + 1] ~= 120 or src[s + 2] ~= 105 or src[s + 3] ~= 102 then
        return 1
    end
    local t = s + 6
    local le = src[t] == 73
    local function u16(o)
        if le then return src[o] + src[o + 1] * 256 end
        return src[o] * 256 + src[o + 1]
    end
    local function u32(o)
        if le then return u16(o) + u16(o + 2) * 65536 end
        return u16(o) * 65536 + u16(o + 2)
    end
    local ifd = t + u32(t + 4)
    if ifd + 2 > e then
        return 1
    end
    for i = 0, u16(ifd) - 1 do
        local entry = ifd + 2 + i * 12
        if entry + 12 > e then
            break
        end
        if u16(entry) == 0x0112 then
            local v = u16(entry + 8)
            return (v >= 1 and v <= 8) and v or 1
        end
    end
    return 1
end

function M.decode(data)
    local src = ffi.cast("const uint8_t*", data)
    local n = #data

    if n < 4 or src[0] ~= 0xFF or src[1] ~= 0xD8 then
        error("JPEG: bad signature", 0)
    end

    local qts, hdc, hac = {}, {}, {}
    local frame, restart_interval = nil, 0
    local adobe_transform
    local orientation = 1
    local any_scan = false
    local damaged = false

    local pos = 2

    local function decode_scan(comps, ss, se, ah, al, start)
        local bitbuf, bitcnt, p = 0, 0, start
        local hit_marker = false
        local eobrun = 0

        local function fill()
            while bitcnt <= 16 do
                local b = 0
                if not hit_marker and p < n then
                    b = src[p]
                    if b == 0xFF then
                        local b2 = p + 1 < n and src[p + 1] or 0xD9
                        if b2 == 0 then
                            p = p + 2
                        else
                            hit_marker = true
                            b = 0
                        end
                    else
                        p = p + 1
                    end
                end
                bitbuf = bor(lshift(bitbuf, 8), b)
                bitcnt = bitcnt + 8
            end
        end

        local function getbits(k)
            if k == 0 then
                return 0
            end
            if bitcnt < k then
                fill()
            end
            bitcnt = bitcnt - k
            local v = band(rshift(bitbuf, bitcnt), lshift(1, k) - 1)
            bitbuf = band(bitbuf, lshift(1, bitcnt) - 1)
            return v
        end

        local function huff(tbl)
            if bitcnt < 16 then
                fill()
            end
            local e = tbl[band(rshift(bitbuf, bitcnt - 16), 0xFFFF)]
            local l = rshift(e, 8)
            if l == 0 then
                error("JPEG: bad Huffman code", 0)
            end
            bitcnt = bitcnt - l
            bitbuf = band(bitbuf, lshift(1, bitcnt) - 1)
            return band(e, 255)
        end

        local function extend(s)
            if s == 0 then
                return 0
            end
            local v = getbits(s)
            if v < lshift(1, s - 1) then
                v = v - lshift(1, s) + 1
            end
            return v
        end

        local progressive = frame.progressive
        local block_fn

        if not progressive then
            block_fn = function(c, off)
                local blk = c.coef
                local t = huff(c.dc)
                c.pred = c.pred + (t == 0 and 0 or extend(t))
                blk[off] = c.pred
                local k = 1
                local ac = c.ac
                while k < 64 do
                    local rs = huff(ac)
                    local s, r = band(rs, 15), rshift(rs, 4)
                    if s == 0 then
                        if r < 15 then
                            break
                        end
                        k = k + 16
                    else
                        k = k + r
                        if k > 63 then
                            break
                        end
                        blk[off + ZZ[k]] = extend(s)
                        k = k + 1
                    end
                end
            end
        elseif ss == 0 then
            if ah == 0 then
                block_fn = function(c, off)
                    local t = huff(c.dc)
                    c.pred = c.pred + (t == 0 and 0 or extend(t))
                    c.coef[off] = c.pred * lshift(1, al)
                end
            else
                block_fn = function(c, off)
                    if getbits(1) == 1 then
                        c.coef[off] = bor(c.coef[off], lshift(1, al))
                    end
                end
            end
        elseif ah == 0 then
            block_fn = function(c, off)
                if eobrun > 0 then
                    eobrun = eobrun - 1
                    return
                end
                local blk, ac = c.coef, c.ac
                local k = ss
                while k <= se do
                    local rs = huff(ac)
                    local s, r = band(rs, 15), rshift(rs, 4)
                    if s == 0 then
                        if r < 15 then
                            eobrun = getbits(r) + lshift(1, r) - 1
                            break
                        end
                        k = k + 16
                    else
                        k = k + r
                        if k > 63 then
                            break
                        end
                        blk[off + ZZ[k]] = extend(s) * lshift(1, al)
                        k = k + 1
                    end
                end
            end
        else
            local p1, m1 = lshift(1, al), -lshift(1, al)
            block_fn = function(c, off)
                local blk, ac = c.coef, c.ac
                local k = ss

                local function refine(z)
                    local coef = blk[off + z]
                    if getbits(1) == 1 and band(coef, p1) == 0 then
                        blk[off + z] = coef >= 0 and coef + p1 or coef + m1
                    end
                end

                if eobrun == 0 then
                    while k <= se do
                        local rs = huff(ac)
                        local s, r = band(rs, 15), rshift(rs, 4)

                        if s ~= 0 then
                            s = getbits(1) == 1 and p1 or m1
                        elseif r ~= 15 then
                            eobrun = lshift(1, r)
                            if r ~= 0 then
                                eobrun = eobrun + getbits(r)
                            end
                            break
                        end

                        repeat
                            local z = ZZ[k]
                            if blk[off + z] ~= 0 then
                                refine(z)
                            else
                                r = r - 1
                                if r < 0 then
                                    break
                                end
                            end
                            k = k + 1
                        until k > se

                        if s ~= 0 and k <= 63 then
                            blk[off + ZZ[k]] = s
                        end
                        k = k + 1
                    end
                end

                if eobrun > 0 then
                    while k <= se do
                        local z = ZZ[k]
                        if blk[off + z] ~= 0 then
                            refine(z)
                        end
                        k = k + 1
                    end
                    eobrun = eobrun - 1
                end
            end
        end

        for _, c in ipairs(comps) do
            c.pred = 0
        end

        local function restart()
            bitbuf, bitcnt, eobrun = 0, 0, 0
            if hit_marker then
                p = p + 2
                hit_marker = false
            else
                while p < n - 1 and not (src[p] == 0xFF and src[p + 1] >= 0xD0 and src[p + 1] <= 0xD7) do
                    p = p + 1
                end
                p = p + 2
            end
            for _, c in ipairs(comps) do
                c.pred = 0
            end
        end

        local total, single
        if #comps == 1 then
            single = comps[1]
            total = single.rbw * single.rbh
        else
            total = frame.mcux * frame.mcuy
        end

        local ok, err = pcall(function()
            for mcu = 0, total - 1 do
                if restart_interval > 0 and mcu > 0 and mcu % restart_interval == 0 then
                    restart()
                end

                if single then
                    local row = floor(mcu / single.rbw)
                    local col = mcu - row * single.rbw
                    block_fn(single, (row * single.bw + col) * 64)
                else
                    local mrow = floor(mcu / frame.mcux)
                    local mcol = mcu - mrow * frame.mcux
                    for _, c in ipairs(comps) do
                        for v = 0, c.v - 1 do
                            for h = 0, c.h - 1 do
                                local row = mrow * c.v + v
                                local col = mcol * c.h + h
                                block_fn(c, (row * c.bw + col) * 64)
                            end
                        end
                    end
                end

                utils.tick()
            end
        end)

        if not ok then
            if not any_scan then
                error(err, 0)
            end
            damaged = true
        end

        -- Locate the next marker.
        if not hit_marker then
            while p < n - 1 and not (src[p] == 0xFF and src[p + 1] ~= 0 and not (src[p + 1] >= 0xD0 and src[p + 1] <= 0xD7)) do
                p = p + 1
            end
        end

        return p
    end

    while pos < n - 1 do
        if src[pos] ~= 0xFF then
            pos = pos + 1
        else
            local m = src[pos + 1]
            if m == 0xFF then
                pos = pos + 1
            elseif m == 0 or m == 0x01 or (m >= 0xD0 and m <= 0xD8) then
                pos = pos + 2
            elseif m == 0xD9 then
                break
            else
                local len = src[pos + 2] * 256 + src[pos + 3]
                local s, e = pos + 4, pos + 2 + len
                if e > n then
                    e = n
                end
                local advance = e

                if m == 0xDB then
                    local q = s
                    while q < e do
                        local pq, tq = rshift(src[q], 4), band(src[q], 15)
                        q = q + 1
                        local t = ffi.new("float[64]")
                        for k = 0, 63 do
                            local v
                            if pq == 0 then
                                v = src[q]
                                q = q + 1
                            else
                                v = src[q] * 256 + src[q + 1]
                                q = q + 2
                            end
                            t[ZZ[k]] = v
                        end
                        qts[tq] = t
                    end
                elseif m == 0xC0 or m == 0xC1 or m == 0xC2 then
                    if src[s] ~= 8 then
                        error("JPEG: only 8-bit precision is supported", 0)
                    end
                    local H, W = src[s + 1] * 256 + src[s + 2], src[s + 3] * 256 + src[s + 4]
                    local nc = src[s + 5]
                    if W < 1 or H < 1 or W * H > 400e6 then
                        error("JPEG: unreasonable image size", 0)
                    end
                    if nc ~= 1 and nc ~= 3 and nc ~= 4 then
                        error("JPEG: unsupported component count", 0)
                    end
                    frame = { w = W, h = H, progressive = (m == 0xC2), comps = {} }
                    local hmax, vmax = 1, 1
                    for i = 0, nc - 1 do
                        local q = s + 6 + i * 3
                        local c = { id = src[q], h = rshift(src[q + 1], 4), v = band(src[q + 1], 15), tq = src[q + 2] }
                        if c.h < 1 or c.h > 4 or c.v < 1 or c.v > 4 then
                            error("JPEG: bad sampling factors", 0)
                        end
                        hmax, vmax = math.max(hmax, c.h), math.max(vmax, c.v)
                        frame.comps[i + 1] = c
                    end
                    frame.hmax, frame.vmax = hmax, vmax
                    frame.mcux = math.ceil(W / (8 * hmax))
                    frame.mcuy = math.ceil(H / (8 * vmax))
                    for _, c in ipairs(frame.comps) do
                        c.bw = frame.mcux * c.h
                        c.bh = frame.mcuy * c.v
                        c.rbw = math.ceil(math.ceil(W * c.h / hmax) / 8)
                        c.rbh = math.ceil(math.ceil(H * c.v / vmax) / 8)
                        c.coef = ffi.new("int16_t[?]", c.bw * c.bh * 64)
                    end
                elseif m == 0xC4 then
                    local q = s
                    while q < e do
                        local tc, th = rshift(src[q], 4), band(src[q], 15)
                        local counts, total = {}, 0
                        for i = 1, 16 do
                            counts[i] = src[q + i]
                            total = total + counts[i]
                        end
                        local symbols = {}
                        for i = 0, total - 1 do
                            symbols[i] = src[q + 17 + i]
                        end
                        local tbl = build_huffman(counts, symbols)
                        if tc == 0 then hdc[th] = tbl else hac[th] = tbl end
                        q = q + 17 + total
                    end
                elseif m == 0xDD then
                    restart_interval = src[s] * 256 + src[s + 1]
                elseif m == 0xEE then
                    if e - s >= 12 and src[s] == 65 and src[s + 1] == 100 and src[s + 2] == 111 then
                        adobe_transform = src[s + 11]
                    end
                elseif m == 0xE1 then
                    orientation = parse_exif_orientation(src, s, e)
                elseif m == 0xC3 or (m >= 0xC5 and m <= 0xC7) or (m >= 0xC9 and m <= 0xCB) or (m >= 0xCD and m <= 0xCF) then
                    error("JPEG: unsupported coding process (arithmetic/lossless/hierarchical)", 0)
                elseif m == 0xDA then
                    if not frame then
                        error("JPEG: scan before frame header", 0)
                    end
                    local ns = src[s]
                    local comps = {}
                    for i = 0, ns - 1 do
                        local cid, tabs = src[s + 1 + i * 2], src[s + 2 + i * 2]
                        local found
                        for _, c in ipairs(frame.comps) do
                            if c.id == cid then found = c end
                        end
                        if not found then
                            error("JPEG: scan references unknown component", 0)
                        end
                        found.dc = hdc[rshift(tabs, 4)]
                        found.ac = hac[band(tabs, 15)]
                        if not found.qt then
                            found.qt = qts[found.tq]
                        end
                        comps[#comps + 1] = found
                    end
                    local q = s + 1 + ns * 2
                    local ss, se, ahl = src[q], src[q + 1], src[q + 2]
                    advance = decode_scan(comps, ss, se, rshift(ahl, 4), band(ahl, 15), e)
                    any_scan = true
                end

                pos = advance
            end
        end
    end

    if not frame or not any_scan then
        error("JPEG: no image data", 0)
    end

    local W, H = frame.w, frame.h
    local hmax, vmax = frame.hmax, frame.vmax
    local ncomp = #frame.comps

    -- Dequantise + inverse DCT into one 8-bit plane per component.
    local tmp = ffi.new("double[64]")
    for _, c in ipairs(frame.comps) do
        local qt = c.qt or qts[c.tq]
        if not qt then
            error("JPEG: missing quantisation table", 0)
        end
        c.stride = c.bw * 8
        c.plane = ffi.new("uint8_t[?]", c.stride * c.bh * 8)
        for by = 0, c.bh - 1 do
            for bx = 0, c.bw - 1 do
                idct_block(c.coef, (by * c.bw + bx) * 64, qt, c.plane, by * 8 * c.stride + bx * 8, c.stride, tmp)
            end
            utils.tick()
        end
        c.coef = nil
    end

    -- Color conversion.
    local out = ffi.new("uint8_t[?]", W * H * 4)

    local xmaps = {}
    for i, c in ipairs(frame.comps) do
        local m = {}
        for x = 0, W - 1 do
            m[x] = floor(x * c.h / hmax)
        end
        xmaps[i] = m
    end

    local crr, cbb, crg, cbg = {}, {}, {}, {}
    for v = 0, 255 do
        crr[v] = 1.402 * (v - 128)
        cbb[v] = 1.772 * (v - 128)
        crg[v] = -0.714136 * (v - 128)
        cbg[v] = -0.344136 * (v - 128)
    end

    local function clamp(v)
        if v < 0 then return 0 end
        if v > 255 then return 255 end
        return v + 0.5
    end

    local c1, c2, c3, c4 = frame.comps[1], frame.comps[2], frame.comps[3], frame.comps[4]
    local ycc = true
    if ncomp == 3 then
        if adobe_transform == 0 or (c1.id == 82 and c2.id == 71 and c3.id == 66) then
            ycc = false
        end
    elseif ncomp == 4 then
        ycc = adobe_transform == 2
    end

    for y = 0, H - 1 do
        local d = y * W * 4
        local r1 = c1.plane + floor(y * c1.v / vmax) * c1.stride
        local x1 = xmaps[1]

        if ncomp == 1 then
            for x = 0, W - 1 do
                local v = r1[x1[x]]
                out[d], out[d + 1], out[d + 2], out[d + 3] = v, v, v, 255
                d = d + 4
            end
        else
            local r2 = c2.plane + floor(y * c2.v / vmax) * c2.stride
            local r3 = c3.plane + floor(y * c3.v / vmax) * c3.stride
            local x2, x3 = xmaps[2], xmaps[3]
            local r4, x4
            if ncomp == 4 then
                r4 = c4.plane + floor(y * c4.v / vmax) * c4.stride
                x4 = xmaps[4]
            end

            for x = 0, W - 1 do
                local a, b, c = r1[x1[x]], r2[x2[x]], r3[x3[x]]
                local r, g, bl
                if ycc then
                    r = clamp(a + crr[c])
                    g = clamp(a + cbg[b] + crg[c])
                    bl = clamp(a + cbb[b])
                else
                    r, g, bl = a, b, c
                end

                if r4 then
                    local k = r4[x4[x]]
                    if ycc then
                        r, g, bl = 255 - r, 255 - g, 255 - bl
                    end
                    r, g, bl = r * k / 255, g * k / 255, bl * k / 255
                end

                out[d], out[d + 1], out[d + 2], out[d + 3] = r, g, bl, 255
                d = d + 4
            end
        end

        utils.tick()
    end

    return { w = W, h = H, buf = out, orientation = orientation, damaged = damaged }
end

return M
