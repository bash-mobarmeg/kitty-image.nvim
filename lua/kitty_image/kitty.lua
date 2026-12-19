-- Kitty graphics protocol layer.
--
-- Images are always sent as raw 32-bit RGBA (optionally zlib-compressed) with
-- direct transmission (t=d), which also works over SSH / `kitten ssh` since
-- no file on the local machine is referenced.  Placements are *virtual*
-- (U=1) and are drawn by Unicode placeholder characters in the buffer.
local ffi = require("ffi")
local utils = require("kitty_image.utils")
local inflate = require("kitty_image.inflate")

local M = {}

local ESC = "\27"
local CHUNK = 4096 -- base64 characters per escape sequence (protocol maximum)

M.config = { tmux = true }

---------------------------------------------------------------------------
-- Output
---------------------------------------------------------------------------
local tty_handle

local function write_tty(data)
    if not tty_handle then
        local f = io.open("/dev/tty", "wb")
        if not f and vim.env.SSH_TTY then
            f = io.open(vim.env.SSH_TTY, "wb")
        end
        if not f then
            return false, "cannot open the terminal"
        end
        f:setvbuf("no")
        tty_handle = f
    end

    local ok, err = tty_handle:write(data)
    if not ok then
        pcall(tty_handle.close, tty_handle)
        tty_handle = nil
        return false, err
    end

    tty_handle:flush()
    return true
end

local function wrap_tmux(s)
    return ESC .. "Ptmux;" .. (s:gsub(ESC, ESC .. ESC)) .. ESC .. "\\"
end

--- Write raw terminal data.  Goes through the TUI when possible (correct for
--- remote UIs and keeps ordering with Neovim's own output); falls back to the
--- controlling terminal otherwise.
function M.write(s)
    if M.config.tmux and vim.env.TMUX and vim.env.TMUX ~= "" then
        s = wrap_tmux(s)
    end

    if vim.api.nvim_ui_send then
        if pcall(vim.api.nvim_ui_send, s) then
            return true
        end
    end

    return write_tty(s)
end

--- Send a list of strings.  Done in slices so Neovim stays responsive.
--- Must be called from inside a task coroutine for slicing to take effect.
function M.send(list)
    local batch, size = {}, 0

    for _, s in ipairs(list) do
        batch[#batch + 1] = s
        size = size + #s

        if size >= 256 * 1024 then
            local ok, err = M.write(table.concat(batch))
            if not ok then
                return false, err
            end
            batch, size = {}, 0
            utils.check()
        end
    end

    if #batch > 0 then
        return M.write(table.concat(batch))
    end

    return true
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------
local function chunked(control, b64, b64_len)
    local out = {}
    local i = 0

    if b64_len == 0 then
        return { ESC .. "_G" .. control .. ";" .. ESC .. "\\" }
    end

    while i < b64_len do
        local n = math.min(CHUNK, b64_len - i)
        local more = (i + n < b64_len) and 1 or 0
        local piece = ffi.string(b64 + i, n)

        if i == 0 then
            out[#out + 1] = ESC .. "_G" .. control .. ",m=" .. more .. ";" .. piece .. ESC .. "\\"
        else
            out[#out + 1] = ESC .. "_G" .. "m=" .. more .. ";" .. piece .. ESC .. "\\"
        end

        i = i + n
    end

    return out
end

local function payload(buf, w, h, compress)
    local len = w * h * 4
    local extra = ""

    if compress then
        local z, zlen = inflate.compress(buf, len, 4)
        if z and zlen < len then
            local b64, b64_len = utils.base64_buf(z, zlen)
            return b64, b64_len, ",o=z"
        end
    end

    local b64, b64_len = utils.base64_buf(buf, len)
    return b64, b64_len, extra
end

--- Transmit an RGBA image (w x h) and create a virtual placement of
--- cols x rows cells.  Returns a list of escape sequences.
function M.transmit(id, buf, w, h, cols, rows, compress)
    local b64, n, extra = payload(buf, w, h, compress)
    local control = string.format("a=T,U=1,i=%d,f=32,s=%d,v=%d,c=%d,r=%d,t=d,q=2%s", id, w, h, cols, rows, extra)
    return chunked(control, b64, n)
end

--- Append an animation frame to image `id`.
function M.add_frame(id, buf, w, h, delay_ms, compress)
    local b64, n, extra = payload(buf, w, h, compress)
    local control = string.format("a=f,i=%d,f=32,s=%d,v=%d,z=%d,t=d,q=2%s", id, w, h, delay_ms, extra)
    return chunked(control, b64, n)
end

--- Set the delay of frame 1 and start looping the animation forever.
function M.animate(id, first_delay_ms)
    return {
        string.format("%s_Ga=a,i=%d,r=1,z=%d,q=2%s\\", ESC, id, first_delay_ms, ESC),
        string.format("%s_Ga=a,i=%d,s=3,v=1,q=2%s\\", ESC, id, ESC),
    }
end

--- Delete an image and free its data in the terminal.
function M.delete(id)
    return M.write(string.format("%s_Ga=d,d=I,i=%d,q=2%s\\", ESC, id, ESC))
end

---------------------------------------------------------------------------
-- Terminal geometry
---------------------------------------------------------------------------
local winsize_ok = false

local function init_ioctl()
    if winsize_ok or vim.fn.has("win32") == 1 then
        return
    end
    pcall(ffi.cdef, [[
        struct kitty_image_winsize { unsigned short row, col, xpixel, ypixel; };
        int ioctl(int fd, unsigned long request, ...);
        int open(const char *path, int flags, ...);
        int close(int fd);
    ]])
    winsize_ok = true
end

--- Cell size in pixels (w, h) or nil when the terminal does not report it.
function M.cell_size()
    local ok, w, h = pcall(function()
        init_ioctl()
        if not winsize_ok then
            return nil
        end

        local request = (vim.fn.has("mac") == 1 or vim.fn.has("bsd") == 1) and 0x40087468 or 0x5413
        local fd = ffi.C.open("/dev/tty", 0)
        if fd < 0 then
            return nil
        end

        local ws = ffi.new("struct kitty_image_winsize")
        local rc = ffi.C.ioctl(fd, request, ws)
        ffi.C.close(fd)

        if rc == 0 and ws.xpixel > 0 and ws.ypixel > 0 and ws.col > 0 and ws.row > 0 then
            return ws.xpixel / ws.col, ws.ypixel / ws.row
        end
        return nil
    end)

    if ok and w then
        return math.floor(w + 0.5), math.floor(h + 0.5)
    end
    return nil
end

--- Heuristic: does the terminal (probably) speak the Kitty graphics protocol?
function M.probably_supported()
    local term, prog = vim.env.TERM or "", vim.env.TERM_PROGRAM or ""
    return term:find("kitty", 1, true) ~= nil
        or term:find("ghostty", 1, true) ~= nil
        or vim.env.KITTY_WINDOW_ID ~= nil
        or vim.env.KITTY_PID ~= nil
        or prog == "ghostty"
        or prog == "WezTerm"
        or vim.env.GHOSTTY_RESOURCES_DIR ~= nil
        or (vim.env.TMUX ~= nil and vim.env.TMUX ~= "")
end

return M
