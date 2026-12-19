-- Shared helpers: file IO, base64, cooperative time slicing.
local ffi = require("ffi")
local bit = require("bit")

local band, bor, lshift, rshift = bit.band, bit.bor, bit.lshift, bit.rshift

local M = {}

local uv = vim and (vim.uv or vim.loop) or nil

function M.now_ms()
    if uv then
        return uv.hrtime() / 1e6
    end
    return os.clock() * 1000
end

---------------------------------------------------------------------------
-- Cooperative multitasking.
-- Long-running decoders call utils.tick() in their loops.  When running inside
-- a task coroutine (see kitty_image.task) they yield after `budget_ms`, which
-- gives control back to Neovim's event loop so the UI never freezes.
---------------------------------------------------------------------------
M.budget_ms = 6

local slice_start = M.now_ms()
local counter = 0

function M.reset_slice()
    slice_start = M.now_ms()
end

function M.check()
    local co, is_main = coroutine.running()
    if not co or is_main then
        return
    end
    if M.now_ms() - slice_start > M.budget_ms then
        coroutine.yield()
        slice_start = M.now_ms()
    end
end

function M.tick()
    counter = counter + 1
    if counter % 16 == 0 then
        M.check()
    end
end

---------------------------------------------------------------------------
-- Files
---------------------------------------------------------------------------
function M.read_file(path)
    local file, err = io.open(path, "rb")

    if not file then
        return nil, "Cannot open file: " .. tostring(err or path)
    end

    local data = file:read("*a")
    file:close()

    if not data then
        return nil, "Cannot read file: " .. path
    end

    return data
end

function M.is_png(data)
    return data:sub(1, 8) == "\137PNG\r\n\26\n"
end

---------------------------------------------------------------------------
-- Base64 (LuaJIT FFI, no per-byte string allocations)
---------------------------------------------------------------------------
local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64 = ffi.new("uint8_t[64]")
for i = 1, 64 do
    B64[i - 1] = ALPHABET:byte(i)
end

--- Encode `len` bytes at `src` (string or uint8_t*) -> (uint8_t[?] buffer, length).
function M.base64_buf(src, len)
    local p = src
    if type(src) == "string" then
        len = len or #src
        p = ffi.cast("const uint8_t*", src)
    end

    local out_len = math.floor((len + 2) / 3) * 4
    local out = ffi.new("uint8_t[?]", out_len)

    local i, o = 0, 0
    while i + 3 <= len do
        local n = bor(lshift(p[i], 16), lshift(p[i + 1], 8), p[i + 2])
        out[o] = B64[rshift(n, 18)]
        out[o + 1] = B64[band(rshift(n, 12), 63)]
        out[o + 2] = B64[band(rshift(n, 6), 63)]
        out[o + 3] = B64[band(n, 63)]
        i = i + 3
        o = o + 4
    end

    local rem = len - i
    if rem == 1 then
        local n = lshift(p[i], 16)
        out[o] = B64[rshift(n, 18)]
        out[o + 1] = B64[band(rshift(n, 12), 63)]
        out[o + 2] = 61
        out[o + 3] = 61
    elseif rem == 2 then
        local n = bor(lshift(p[i], 16), lshift(p[i + 1], 8))
        out[o] = B64[rshift(n, 18)]
        out[o + 1] = B64[band(rshift(n, 12), 63)]
        out[o + 2] = B64[band(rshift(n, 6), 63)]
        out[o + 3] = 61
    end

    return out, out_len
end

function M.base64(data)
    local buf, len = M.base64_buf(data)
    return ffi.string(buf, len)
end

local next_id = math.random(1, 0xFFFF00)

--- Unique Kitty image ID in 1..0xFFFFFF (24 bit, encoded as a foreground color).
function M.generate_id()
    next_id = next_id % 0xFFFFFE + 1
    return next_id
end

return M
