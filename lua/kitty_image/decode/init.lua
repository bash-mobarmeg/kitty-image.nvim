-- Format detection and decoding.
--
-- Pure Lua (no external tools): PNG, JPEG (baseline + progressive), GIF
-- (animated), BMP, ICO/CUR, TIFF (uncompressed / PackBits / Deflate).
-- Via optional external converters (see backend.lua): WebP, AVIF, SVG, and
-- any file the pure Lua decoders reject.
local utils = require("kitty_image.utils")
local task = require("kitty_image.task")
local backend = require("kitty_image.backend")
local scale = require("kitty_image.scale")

local M = {}

local native = {
    png = "kitty_image.decode.png",
    jpeg = "kitty_image.decode.jpeg",
    gif = "kitty_image.decode.gif",
    bmp = "kitty_image.decode.bmp",
    ico = "kitty_image.decode.ico",
    tiff = "kitty_image.decode.tiff",
}

M.EXTENSIONS = {
    png = "png", jpg = "jpeg", jpeg = "jpeg", jpe = "jpeg", jfif = "jpeg",
    gif = "gif", bmp = "bmp", dib = "bmp", ico = "ico", cur = "ico",
    tif = "tiff", tiff = "tiff", webp = "webp", avif = "avif", svg = "svg",
}

--- Detect the format from file contents. Returns nil when unknown.
function M.detect(data)
    local h = data:sub(1, 16)

    if h:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
    if h:sub(1, 3) == "\255\216\255" then return "jpeg" end
    if h:sub(1, 6) == "GIF87a" or h:sub(1, 6) == "GIF89a" then return "gif" end
    if h:sub(1, 2) == "BM" then return "bmp" end
    if h:sub(1, 4) == "\0\0\1\0" or h:sub(1, 4) == "\0\0\2\0" then return "ico" end
    if h:sub(1, 4) == "II*\0" or h:sub(1, 4) == "MM\0*" then return "tiff" end
    if h:sub(1, 4) == "RIFF" and h:sub(9, 12) == "WEBP" then return "webp" end
    if h:sub(5, 8) == "ftyp" then
        local brand = h:sub(9, 12)
        if brand == "avif" or brand == "avis" then
            return "avif"
        end
        return "avif" -- other HEIF family brands are handled by the same converters
    end

    local head = data:sub(1, 2048):lower()
    if head:find("<svg", 1, true) then
        return "svg"
    end

    return nil
end

local function finish(img, fmt)
    if img.orientation and img.orientation > 1 then
        local buf, w, h = scale.orient(img.buf, img.w, img.h, img.orientation)
        img.buf, img.w, img.h = buf, w, h
    end
    img.format = fmt
    return img
end

--- Decode asynchronously.  cb(img|nil, err).
---   opts.max_frames, opts.svg_width, opts.commands (backend overrides)
--- Returns a handle with :cancel().
function M.load(path, opts, cb)
    opts = opts or {}
    local data, read_err = utils.read_file(path)

    if not data then
        vim.schedule(function() cb(nil, read_err) end)
        return { cancel = function() end }
    end

    local fmt = M.detect(data)
    if not fmt then
        local ext = path:match("%.([^./\\]+)$")
        fmt = ext and M.EXTENSIONS[ext:lower()] or nil
    end

    if not fmt then
        vim.schedule(function() cb(nil, "Unrecognised image format") end)
        return { cancel = function() end }
    end

    local handle = { cancelled = false }
    local inner

    function handle.cancel()
        handle.cancelled = true
        if inner then inner.cancel() end
    end

    local function via_backend(reason)
        backend.convert(path, fmt, { width = opts.svg_width, commands = opts.commands }, function(png, err)
            if handle.cancelled then return end
            if not png then
                local msg = (fmt:upper()) .. " cannot be decoded natively"
                if reason then msg = reason end
                cb(nil, msg .. " (" .. tostring(err) .. ")")
                return
            end
            inner = task.run(function()
                return finish(require(native.png).decode(png), fmt)
            end, function(img, e)
                if handle.cancelled then return end
                if img then
                    img.backend = true
                    cb(img)
                else
                    cb(nil, e)
                end
            end)
        end)
    end

    if not native[fmt] then
        via_backend(nil)
        return handle
    end

    inner = task.run(function()
        return finish(require(native[fmt]).decode(data, opts), fmt)
    end, function(img, err)
        if handle.cancelled then return end
        if img then
            cb(img)
        else
            via_backend("Native " .. fmt:upper() .. " decoder failed: " .. tostring(err))
        end
    end)

    return handle
end

return M
