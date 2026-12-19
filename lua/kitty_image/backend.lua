-- Optional external converters for formats that are not decoded in pure Lua
-- (WebP, AVIF, SVG, exotic TIFF, progressive-less failures, ...).
-- Each candidate converts the input file to a PNG which is then decoded by
-- the native PNG decoder.  The first installed candidate that succeeds wins.
local M = {}

local PY = "import sys;from PIL import Image;im=Image.open(sys.argv[1]);im.load();"
    .. "im.convert('RGBA').save(sys.argv[2],'PNG')"

-- {in} / {out} / {width} are substituted.
M.candidates = {
    webp = {
        { "dwebp", "{in}", "-o", "{out}" },
        { "magick", "{in}[0]", "png:{out}" },
        { "convert", "{in}[0]", "png:{out}" },
        { "vipsthumbnail", "{in}", "-s", "16384", "-o", "{out}" },
        { "ffmpeg", "-v", "error", "-y", "-i", "{in}", "-frames:v", "1", "{out}" },
        { "python3", "-c", PY, "{in}", "{out}" },
    },
    avif = {
        { "avifdec", "{in}", "{out}" },
        { "heif-convert", "{in}", "{out}" },
        { "magick", "{in}[0]", "png:{out}" },
        { "convert", "{in}[0]", "png:{out}" },
        { "vips", "copy", "{in}", "{out}" },
        { "ffmpeg", "-v", "error", "-y", "-i", "{in}", "-frames:v", "1", "{out}" },
        { "python3", "-c", PY, "{in}", "{out}" },
    },
    svg = {
        { "rsvg-convert", "-f", "png", "-w", "{width}", "-o", "{out}", "{in}" },
        { "magick", "-background", "none", "-density", "300", "{in}", "-resize", "{width}x", "png:{out}" },
        { "inkscape", "{in}", "--export-type=png", "--export-width={width}", "--export-filename={out}" },
        { "convert", "-background", "none", "-density", "300", "{in}", "-resize", "{width}x", "png:{out}" },
        { "vips", "copy", "{in}", "{out}" },
    },
    tiff = {
        { "magick", "{in}[0]", "png:{out}" },
        { "convert", "{in}[0]", "png:{out}" },
        { "vips", "copy", "{in}", "{out}" },
        { "ffmpeg", "-v", "error", "-y", "-i", "{in}", "-frames:v", "1", "{out}" },
        { "python3", "-c", PY, "{in}", "{out}" },
    },
    -- Generic fallback for anything native decoding rejected.
    any = {
        { "magick", "{in}[0]", "png:{out}" },
        { "convert", "{in}[0]", "png:{out}" },
        { "vips", "copy", "{in}", "{out}" },
        { "ffmpeg", "-v", "error", "-y", "-i", "{in}", "-frames:v", "1", "{out}" },
        { "python3", "-c", PY, "{in}", "{out}" },
    },
}

local function run(cmd, cb)
    local function done(code, err)
        vim.schedule(function()
            cb(code, err)
        end)
    end

    if vim.system then
        local ok = pcall(vim.system, cmd, { text = true }, function(res)
            done(res.code, res.stderr)
        end)
        if not ok then
            done(-1, "failed to start " .. cmd[1])
        end
        return
    end

    local err = {}
    local id = vim.fn.jobstart(cmd, {
        stderr_buffered = true,
        on_stderr = function(_, d)
            err = d
        end,
        on_exit = function(_, code)
            done(code, table.concat(err, "\n"))
        end,
    })
    if id <= 0 then
        done(-1, "failed to start " .. cmd[1])
    end
end

--- Which tools could handle `fmt` (for error messages).
function M.tool_names(fmt)
    local names, seen = {}, {}
    for _, c in ipairs(M.candidates[fmt] or M.candidates.any) do
        if not seen[c[1]] and c[1] ~= "python3" then
            seen[c[1]] = true
            names[#names + 1] = c[1]
        end
    end
    return names
end

--- Convert `path` of format `fmt` to PNG data.  cb(png_data|nil, err).
function M.convert(path, fmt, opts, cb)
    opts = opts or {}
    local list = {}

    for _, c in ipairs(opts.commands and opts.commands[fmt] or M.candidates[fmt] or M.candidates.any) do
        if vim.fn.executable(c[1]) == 1 then
            list[#list + 1] = c
        end
    end

    if #list == 0 then
        cb(nil, "no converter installed (install one of: " .. table.concat(M.tool_names(fmt), ", ") .. ")")
        return
    end

    local out = vim.fn.tempname() .. ".png"
    local idx, last_err = 0, nil

    local function try_next()
        idx = idx + 1
        local c = list[idx]
        if not c then
            pcall(os.remove, out)
            cb(nil, (last_err and last_err ~= "") and last_err or "conversion failed")
            return
        end

        local cmd = {}
        for i, a in ipairs(c) do
            cmd[i] = a:gsub("{in}", function() return path end)
                :gsub("{out}", function() return out end)
                :gsub("{width}", function() return tostring(opts.width or 1024) end)
        end

        run(cmd, function(code, err)
            local f = code == 0 and io.open(out, "rb")
            if f then
                local data = f:read("*a")
                f:close()
                pcall(os.remove, out)
                if data and #data > 8 and data:sub(2, 4) == "PNG" then
                    cb(data)
                    return
                end
            end
            last_err = c[1] .. ": " .. ((err and err ~= "") and err:gsub("%s+$", "") or ("exit " .. tostring(code)))
            try_next()
        end)
    end

    try_next()
end

return M
