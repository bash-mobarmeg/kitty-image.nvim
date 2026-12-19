-- zlib/deflate support.
-- Uses the system libz through LuaJIT FFI when it can be loaded (fast), and
-- falls back to a complete pure Lua inflate implementation otherwise.
local ffi = require("ffi")
local bit = require("bit")
local utils = require("kitty_image.utils")

local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift

local M = {}

---------------------------------------------------------------------------
-- Optional native zlib
---------------------------------------------------------------------------
local zlib

do
    pcall(ffi.cdef, [[
        int uncompress(uint8_t *dest, unsigned long *destLen,
                       const uint8_t *source, unsigned long sourceLen);
        int compress2(uint8_t *dest, unsigned long *destLen,
                      const uint8_t *source, unsigned long sourceLen, int level);
        unsigned long compressBound(unsigned long sourceLen);
    ]])

    for _, name in ipairs({ "z", "libz.so.1", "libz.dylib", "zlib1", "libz" }) do
        local ok, lib = pcall(ffi.load, name)
        if ok and lib then
            local ok2 = pcall(function()
                return lib.compressBound
            end)
            if ok2 then
                zlib = lib
                break
            end
        end
    end
end

M.native = zlib ~= nil
M.use_native = true

--- Compress `len` bytes at `ptr` (uint8_t*) with zlib. Returns (cdata, length) or nil.
function M.compress(ptr, len, level)
    if not (zlib and M.use_native) then
        return nil
    end

    local bound = tonumber(zlib.compressBound(len))
    local dest = ffi.new("uint8_t[?]", bound)
    local dest_len = ffi.new("unsigned long[1]", bound)

    if zlib.compress2(dest, dest_len, ptr, len, level or 4) ~= 0 then
        return nil
    end

    return dest, tonumber(dest_len[0])
end

---------------------------------------------------------------------------
-- Pure Lua inflate
---------------------------------------------------------------------------
local LBASE = { [0] = 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 }
local LEXT = { [0] = 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 }
local DBASE = { [0] = 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
    257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 }
local DEXT = { [0] = 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 }
local CL_ORDER = { [0] = 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 }

-- Build a lookup table indexed by the next `maxlen` stream bits.
-- Entry = code_length * 65536 + symbol.
local function build_table(lens, n)
    local maxlen = 0
    local count = {}

    for i = 0, n - 1 do
        local l = lens[i]
        if l > maxlen then
            maxlen = l
        end
        count[l] = (count[l] or 0) + 1
    end

    count[0] = 0

    if maxlen == 0 then
        return {}, 1
    end

    local next_code = {}
    local code = 0
    for l = 1, maxlen do
        code = lshift(code + (count[l - 1] or 0), 1)
        next_code[l] = code
    end

    local size = lshift(1, maxlen)
    local tbl = {}

    for sym = 0, n - 1 do
        local l = lens[sym]
        if l > 0 then
            local c = next_code[l]
            next_code[l] = c + 1

            local r = 0
            for _ = 1, l do
                r = bor(lshift(r, 1), band(c, 1))
                c = rshift(c, 1)
            end

            local entry = l * 65536 + sym
            for idx = r, size - 1, lshift(1, l) do
                tbl[idx] = entry
            end
        end
    end

    return tbl, maxlen
end

local fixed_lit, fixed_lit_bits, fixed_dist, fixed_dist_bits

local function init_fixed()
    if fixed_lit then
        return
    end

    local lens = {}
    for i = 0, 143 do lens[i] = 8 end
    for i = 144, 255 do lens[i] = 9 end
    for i = 256, 279 do lens[i] = 7 end
    for i = 280, 287 do lens[i] = 8 end
    fixed_lit, fixed_lit_bits = build_table(lens, 288)

    local dl = {}
    for i = 0, 29 do dl[i] = 5 end
    fixed_dist, fixed_dist_bits = build_table(dl, 30)
end

--- Inflate a raw deflate stream starting at 0-based offset `start`.
function M.inflate_raw(data, start)
    init_fixed()

    local src = ffi.cast("const uint8_t*", data)
    local srclen = #data

    local ip = start or 0
    local bitbuf, bitcnt = 0, 0

    local cap = math.max(srclen * 4, 4096)
    local out = ffi.new("uint8_t[?]", cap)
    local op = 0

    local function ensure(extra)
        if op + extra > cap then
            local ncap = cap
            while op + extra > ncap do
                ncap = ncap * 2
            end
            local nbuf = ffi.new("uint8_t[?]", ncap)
            ffi.copy(nbuf, out, op)
            out = nbuf
            cap = ncap
        end
    end

    local function fill(n)
        while bitcnt < n do
            local b = 0
            if ip < srclen then
                b = src[ip]
            elseif ip > srclen + 8 then
                error("inflate: truncated data", 0)
            end
            ip = ip + 1
            bitbuf = bor(bitbuf, lshift(b, bitcnt))
            bitcnt = bitcnt + 8
        end
    end

    local function getbits(n)
        if n == 0 then
            return 0
        end
        fill(n)
        local v = band(bitbuf, lshift(1, n) - 1)
        bitbuf = rshift(bitbuf, n)
        bitcnt = bitcnt - n
        return v
    end

    local function decode(tbl, maxlen)
        fill(maxlen)
        local e = tbl[band(bitbuf, lshift(1, maxlen) - 1)]
        if not e then
            error("inflate: invalid huffman code", 0)
        end
        local l = rshift(e, 16)
        bitbuf = rshift(bitbuf, l)
        bitcnt = bitcnt - l
        return band(e, 65535)
    end

    local function codes(lit, litbits, dist, distbits)
        local budget = 0
        while true do
            local sym = decode(lit, litbits)

            if sym < 256 then
                if op >= cap then
                    ensure(1)
                end
                out[op] = sym
                op = op + 1
            elseif sym == 256 then
                return
            else
                sym = sym - 257
                if sym > 28 then
                    error("inflate: bad length symbol", 0)
                end
                local len = LBASE[sym] + getbits(LEXT[sym])
                local ds = decode(dist, distbits)
                if ds > 29 then
                    error("inflate: bad distance symbol", 0)
                end
                local d = DBASE[ds] + getbits(DEXT[ds])
                if d > op then
                    error("inflate: distance too far back", 0)
                end
                ensure(len)
                local from = op - d
                for k = 0, len - 1 do
                    out[op + k] = out[from + k]
                end
                op = op + len
            end

            budget = budget + 1
            if budget >= 32768 then
                budget = 0
                utils.check()
            end
        end
    end

    local final
    repeat
        final = getbits(1)
        local btype = getbits(2)

        if btype == 0 then
            bitbuf, bitcnt = 0, 0
            if ip + 4 > srclen then
                error("inflate: truncated stored block", 0)
            end
            local len = src[ip] + src[ip + 1] * 256
            ip = ip + 4
            if ip + len > srclen then
                len = srclen - ip
            end
            ensure(len)
            ffi.copy(out + op, src + ip, len)
            op = op + len
            ip = ip + len
        elseif btype == 1 then
            codes(fixed_lit, fixed_lit_bits, fixed_dist, fixed_dist_bits)
        elseif btype == 2 then
            local hlit = getbits(5) + 257
            local hdist = getbits(5) + 1
            local hclen = getbits(4) + 4

            local cl = {}
            for i = 0, 18 do cl[i] = 0 end
            for i = 0, hclen - 1 do
                cl[CL_ORDER[i]] = getbits(3)
            end

            local cl_tbl, cl_bits = build_table(cl, 19)
            local lens = {}
            local i = 0
            local total = hlit + hdist

            while i < total do
                local sym = decode(cl_tbl, cl_bits)
                if sym < 16 then
                    lens[i] = sym
                    i = i + 1
                else
                    local rep, val
                    if sym == 16 then
                        if i == 0 then
                            error("inflate: bad repeat", 0)
                        end
                        val = lens[i - 1]
                        rep = 3 + getbits(2)
                    elseif sym == 17 then
                        val = 0
                        rep = 3 + getbits(3)
                    else
                        val = 0
                        rep = 11 + getbits(7)
                    end
                    for _ = 1, rep do
                        if i < total then
                            lens[i] = val
                            i = i + 1
                        end
                    end
                end
            end

            local ll, dl = {}, {}
            for k = 0, hlit - 1 do ll[k] = lens[k] end
            for k = 0, hdist - 1 do dl[k] = lens[hlit + k] end

            local lit, litbits = build_table(ll, hlit)
            local dist, distbits = build_table(dl, hdist)
            codes(lit, litbits, dist, distbits)
        else
            error("inflate: invalid block type", 0)
        end
    until final == 1

    return out, op
end

--- Inflate a zlib stream (2 byte header). Returns (uint8_t[?] buffer, length).
-- `expected` is the exact output size when known (PNG), which lets native
-- zlib decode in a single call.
function M.inflate(data, expected)
    if #data < 2 then
        error("inflate: empty stream", 0)
    end

    local cmf, flg = data:byte(1, 2)
    if band(cmf, 15) ~= 8 or ((cmf * 256 + flg) % 31) ~= 0 then
        error("inflate: not a zlib stream", 0)
    end

    if zlib and M.use_native then
        local cap = expected or math.max(#data * 4, 4096)
        for _ = 1, 6 do
            local dest = ffi.new("uint8_t[?]", cap)
            local dest_len = ffi.new("unsigned long[1]", cap)
            local rc = zlib.uncompress(dest, dest_len, data, #data)

            if rc == 0 then
                return dest, tonumber(dest_len[0])
            end
            if rc ~= -5 then
                break
            end
            cap = cap * 2
        end
        -- Fall through: the pure implementation tolerates damaged data.
    end

    local start = band(flg, 32) ~= 0 and 6 or 2
    return M.inflate_raw(data, start)
end

return M
