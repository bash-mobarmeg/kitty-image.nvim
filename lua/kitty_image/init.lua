local M = {}

local kitty = require("kitty_image.kitty")
local utils = require("kitty_image.utils")
local decode = require("kitty_image.decode")
local scale = require("kitty_image.scale")
local task = require("kitty_image.task")

M.config = {
    -- Maximum size of the image in terminal cells. nil = the window size.
    width = nil,
    max_height = nil,

    -- Re-render when the window / terminal is resized.
    auto_resize = true,
    -- Preview images automatically when they are opened as files.
    auto_open = true,

    -- "bilinear": smooth fit-to-window (area averaging when shrinking)
    -- "nearest" : genuine nearest-neighbour fit-to-window (pixel art)
    -- "original": 1:1 pixels, no scaling (scroll if larger than the window)
    scaling = "bilinear",
    -- nearest mode: enlarge by whole-number factors only (perfectly even pixels).
    integer_scale = true,
    -- Enlarge images that are smaller than the window.
    upscale = true,
    -- Center the image in the window.
    center = true,

    -- Cell size in pixels when the terminal does not report it (e.g. some SSH setups).
    cell_width = nil,
    cell_height = nil,

    -- Compress pixel data with zlib before sending (needs libz; big win over SSH).
    compress = true,
    -- Play animated GIFs (uses Kitty's native animation, no Neovim timers).
    animate = true,
    max_frames = 200,

    -- Number of transmitted sizes / decoded images to keep around.
    cache_size = 3,
    debounce = 100,

    -- Wrap escape sequences for tmux passthrough (needs `allow-passthrough on`).
    tmux = true,

    -- Optional override of the converter commands, see kitty_image/backend.lua.
    backends = nil,

    -- Optional: full Kitty row/column diacritic list (code points).  The
    -- default holds 24 verified entries; larger images are split into tiles.
    diacritics = nil,

    -- Files opened with these extensions are previewed (add "svg" to preview
    -- SVG files instead of editing them as text).
    extensions = {
        "png", "jpg", "jpeg", "jpe", "jfif", "gif", "webp", "bmp",
        "tif", "tiff", "ico", "cur", "avif",
    },

    notify_display = false,
}

local DEFAULT_DIACRITICS = {
    0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F,
    0x0346, 0x034A, 0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357,
    0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369,
}

local MAX_PX = 8192
local PLACEHOLDER_CP = 0x10EEEE
local NS = vim.api.nvim_create_namespace("kitty_image")
local AUGROUP = "KittyImage"
local FALLBACK_CELL = { 10, 20 }

local views = {} -- [bufnr] = view
local decoded = { order = {}, map = {} }
local cell_cache
local warned = {}

local function notify(message, level)
    vim.notify(message, level or vim.log.levels.INFO, { title = "Kitty Image" })
end

local function warn_once(key, message)
    if not warned[key] then
        warned[key] = true
        notify(message, vim.log.levels.WARN)
    end
end

---------------------------------------------------------------------------
-- Placeholder text
---------------------------------------------------------------------------
local glyphs -- { placeholder = str, d = { [0..n-1] = str }, cells = {[r][c]} }

local function get_glyphs()
    local list = M.config.diacritics
    if type(list) ~= "table" or #list < 2 then
        list = DEFAULT_DIACRITICS
    end

    if glyphs and glyphs.source == list then
        return glyphs
    end

    local g = { source = list, n = #list, d = {}, cells = {} }
    g.placeholder = vim.fn.nr2char(PLACEHOLDER_CP)
    for i, cp in ipairs(list) do
        g.d[i - 1] = vim.fn.nr2char(cp)
    end
    for r = 0, g.n - 1 do
        g.cells[r] = {}
        for c = 0, g.n - 1 do
            g.cells[r][c] = g.placeholder .. g.d[r] .. g.d[c]
        end
    end

    glyphs = g
    return g
end

---------------------------------------------------------------------------
-- Terminal geometry
---------------------------------------------------------------------------
local function cell_dims()
    local cfg = M.config
    if cfg.cell_width and cfg.cell_height then
        return cfg.cell_width, cfg.cell_height
    end

    if not cell_cache then
        local w, h = kitty.cell_size()
        if not w then
            warn_once(
                "cellsize",
                "The terminal does not report its cell size in pixels; assuming "
                    .. FALLBACK_CELL[1] .. "x" .. FALLBACK_CELL[2]
                    .. ". Set cell_width/cell_height in setup() for pixel-perfect output."
            )
            w, h = FALLBACK_CELL[1], FALLBACK_CELL[2]
        end
        cell_cache = { w, h }
    end

    return cfg.cell_width or cell_cache[1], cfg.cell_height or cell_cache[2]
end

---------------------------------------------------------------------------
-- Window options
---------------------------------------------------------------------------
local WIN_OPTIONS = {
    number = false, relativenumber = false, signcolumn = "no", foldcolumn = "0",
    wrap = false, cursorline = false, cursorcolumn = false, list = false,
    spell = false, colorcolumn = "", scrolloff = 0, sidescrolloff = 0,
    statuscolumn = "", conceallevel = 0,
}

local function attach_window(view, win)
    if not vim.api.nvim_win_is_valid(win) or view.wins[win] then
        return
    end

    local saved = {}
    for name, value in pairs(WIN_OPTIONS) do
        local ok, old = pcall(vim.api.nvim_get_option_value, name, { scope = "local", win = win })
        if ok then
            saved[name] = old
            pcall(vim.api.nvim_set_option_value, name, value, { scope = "local", win = win })
        end
    end

    view.wins[win] = saved
end

local function detach_window(view, win)
    local saved = view.wins[win]
    view.wins[win] = nil

    if not saved or not vim.api.nvim_win_is_valid(win) then
        return
    end

    for name, value in pairs(saved) do
        pcall(vim.api.nvim_set_option_value, name, value, { scope = "local", win = win })
    end
end

---------------------------------------------------------------------------
-- Buffer helpers
---------------------------------------------------------------------------
local function set_lines(buf, lines)
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].modified = false
end

local function prepare_buffer(buf)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "kitty-image"
    vim.bo[buf].modeline = false
end

local function find_window(buf)
    local cur = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_buf(cur) == buf then
        return cur
    end
    local wins = vim.fn.win_findbuf(buf)
    return wins[1]
end

---------------------------------------------------------------------------
-- Terminal image entries (one transmitted size of the image = one entry)
---------------------------------------------------------------------------
local function hl_group(id)
    return "KittyImageId" .. id
end

local function define_hl(id)
    -- Kitty reads the image ID from the placeholder's foreground color.
    vim.api.nvim_set_hl(0, hl_group(id), { fg = id })
end

local function drop_entry(entry)
    local seq = {}
    for _, t in ipairs(entry.tiles) do
        seq[#seq + 1] = string.format("\27_Ga=d,d=I,i=%d,q=2\27\\", t.id)
        pcall(vim.api.nvim_set_hl, 0, hl_group(t.id), {})
    end
    if #seq > 0 then
        pcall(kitty.write, table.concat(seq))
    end
    entry.tiles = {}
end

local function cancel_build(view)
    if view.task then
        view.task.cancel()
        view.task = nil
    end
    if view.building then
        drop_entry(view.building)
        view.building = nil
    end
end

local function cache_touch(view, key)
    for i, k in ipairs(view.order) do
        if k == key then
            table.remove(view.order, i)
            break
        end
    end
    view.order[#view.order + 1] = key

    while #view.order > math.max(1, M.config.cache_size) do
        local old = table.remove(view.order, 1)
        local entry = view.cache[old]
        if entry and entry ~= view.active then
            drop_entry(entry)
            view.cache[old] = nil
        elseif entry == view.active then
            table.insert(view.order, 1, old)
            break
        end
    end
end

-- Fill the buffer with placeholder cells for `entry`.
local function apply_entry(view, entry, L)
    local buf = view.buf
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end

    local g = get_glyphs()
    local lines = {}
    local pad = string.rep(" ", L.pad_left)
    local marks = {}

    for _ = 1, L.pad_top do
        lines[#lines + 1] = ""
    end

    -- Tiles in each tile row, left to right.
    local by_row = {}
    for _, t in ipairs(entry.tiles) do
        by_row[t.tr] = by_row[t.tr] or {}
        table.insert(by_row[t.tr], t)
    end

    for row = 0, entry.rows - 1 do
        local tr = math.floor(row / g.n)
        local r = row - tr * g.n
        local parts, col = { pad }, #pad

        local tiles = by_row[tr] or {}
        table.sort(tiles, function(a, b) return a.tc < b.tc end)

        for _, t in ipairs(tiles) do
            local seg = {}
            for c = 0, t.cols - 1 do
                seg[#seg + 1] = g.cells[r][c]
            end
            local text = table.concat(seg)
            parts[#parts + 1] = text
            marks[#marks + 1] = { #lines, col, col + #text, t.id }
            col = col + #text
        end

        lines[#lines + 1] = table.concat(parts)
    end

    set_lines(buf, lines)

    for _, t in ipairs(entry.tiles) do
        define_hl(t.id)
    end
    for _, m in ipairs(marks) do
        vim.api.nvim_buf_set_extmark(buf, NS, m[1], m[2], {
            end_col = m[3],
            hl_group = hl_group(m[4]),
            priority = 200,
        })
    end

    view.active = entry
    view.active_key = L.key
    view.active_pad = L.pad_left .. ":" .. L.pad_top

    local win = view.win
    if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        local cur = vim.api.nvim_win_get_cursor(win)
        local row = math.min(cur[1], #lines)
        if view.fresh then
            row = 1
            view.fresh = false
        end
        pcall(vim.api.nvim_win_set_cursor, win, { row, 0 })
    end
end

---------------------------------------------------------------------------
-- Layout: how big (in pixels and cells) should the image be?
---------------------------------------------------------------------------
local function layout(view)
    local win, img = view.win, view.img
    local winw, winh = vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win)
    local cw, ch = cell_dims()
    local mode = view.scaling
    local cfg = M.config

    local filter = mode == "original" and "nearest" or mode
    local tw, th

    if mode == "original" then
        local s = math.min(1, MAX_PX / img.w, MAX_PX / img.h)
        tw, th = math.max(1, math.floor(img.w * s + 0.5)), math.max(1, math.floor(img.h * s + 0.5))
    else
        local maxc = math.min(winw, cfg.width or math.huge)
        local maxr = math.min(winh, cfg.max_height or math.huge)
        local box_w = math.max(cw, math.min(maxc * cw, MAX_PX))
        local box_h = math.max(ch, math.min(maxr * ch, MAX_PX))

        local s = math.min(box_w / img.w, box_h / img.h)
        if not cfg.upscale then
            s = math.min(s, 1)
        end
        if filter == "nearest" and s >= 1 and cfg.integer_scale then
            s = math.floor(s)
        end

        tw = math.min(box_w, math.max(1, math.floor(img.w * s + 0.5)))
        th = math.min(box_h, math.max(1, math.floor(img.h * s + 0.5)))
    end

    local cols, rows = math.ceil(tw / cw), math.ceil(th / ch)
    local canvas_w, canvas_h = cols * cw, rows * ch
    local ox, oy = math.floor((canvas_w - tw) / 2), math.floor((canvas_h - th) / 2)

    local pad_left, pad_top = 0, 0
    if cfg.center and mode ~= "original" then
        pad_left = math.max(0, math.floor((winw - cols) / 2))
        pad_top = math.max(0, math.floor((winh - rows) / 2))
    end

    return {
        tw = tw, th = th, cols = cols, rows = rows, cw = cw, ch = ch,
        ox = ox, oy = oy, filter = filter, pad_left = pad_left, pad_top = pad_top,
        key = table.concat({ tw, th, cols, rows, cw, ch, filter }, ","),
    }
end

-- Runs inside a task coroutine.
local function build_entry(view, L, gen)
    local g = get_glyphs()
    local img = view.img
    local cfg = M.config
    local canvas_w, canvas_h = L.cols * L.cw, L.rows * L.ch

    local tcols, trows = math.ceil(L.cols / g.n), math.ceil(L.rows / g.n)
    local entry = { tiles = {}, cols = L.cols, rows = L.rows }
    view.building = entry

    local function tile_buffer(canvas, t)
        if tcols == 1 and trows == 1 then
            return canvas
        end
        return scale.crop(canvas, canvas_w, t.c0 * L.cw, t.r0 * L.ch, t.cols * L.cw, t.rows * L.ch)
    end

    local canvas = scale.resize(img.buf, img.w, img.h, L.tw, L.th, L.filter, canvas_w, canvas_h, L.ox, L.oy)

    for tr = 0, trows - 1 do
        for tc = 0, tcols - 1 do
            local t = {
                id = utils.generate_id(), tr = tr, tc = tc,
                c0 = tc * g.n, r0 = tr * g.n,
            }
            t.cols = math.min(g.n, L.cols - t.c0)
            t.rows = math.min(g.n, L.rows - t.r0)
            entry.tiles[#entry.tiles + 1] = t

            local ok, err = kitty.send(kitty.transmit(
                t.id, tile_buffer(canvas, t), t.cols * L.cw, t.rows * L.ch, t.cols, t.rows, cfg.compress
            ))
            if not ok then
                error("terminal write failed: " .. tostring(err), 0)
            end
            utils.check()
        end
    end

    -- Show the first frame right away, stream the remaining animation frames after.
    if view.gen == gen then
        apply_entry(view, entry, L)
    end

    local frames = img.frames
    if frames and cfg.animate and #frames > 1 then
        for k = 2, #frames do
            local fc = scale.resize(frames[k].buf, img.w, img.h, L.tw, L.th, L.filter, canvas_w, canvas_h, L.ox, L.oy)
            for _, t in ipairs(entry.tiles) do
                kitty.send(kitty.add_frame(
                    t.id, tile_buffer(fc, t), t.cols * L.cw, t.rows * L.ch, frames[k].delay, cfg.compress
                ))
            end
            utils.check()
        end
        for _, t in ipairs(entry.tiles) do
            kitty.send(kitty.animate(t.id, frames[1].delay))
        end
    end

    return entry
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------
local function render(view, force)
    local buf = view.buf
    if views[buf] ~= view or not view.img or not vim.api.nvim_buf_is_valid(buf) then
        return
    end

    local win = find_window(buf)
    if not win then
        view.dirty = true -- re-rendered on BufWinEnter
        return
    end

    view.win = win
    view.dirty = false
    attach_window(view, win)

    local L = layout(view)
    local pad = L.pad_left .. ":" .. L.pad_top

    if not force and view.active_key == L.key and view.active_pad == pad then
        return
    end

    cancel_build(view)
    view.gen = view.gen + 1
    local gen = view.gen

    local entry = view.cache[L.key]
    if entry and #entry.tiles > 0 then
        cache_touch(view, L.key)
        apply_entry(view, entry, L)
        return
    end

    view.task = task.run(function()
        return build_entry(view, L, gen)
    end, function(result, err)
        view.task = nil
        if view.gen ~= gen or views[buf] ~= view then
            return
        end

        if not result then
            if view.building then
                drop_entry(view.building)
            end
            view.building = nil
            notify("Image rendering failed: " .. tostring(err), vim.log.levels.ERROR)
            return
        end

        view.building = nil
        view.cache[L.key] = result
        cache_touch(view, L.key)

        if M.config.notify_display then
            notify("Displaying " .. vim.fn.fnamemodify(view.path, ":t"))
        end
    end)
end

---------------------------------------------------------------------------
-- Loading
---------------------------------------------------------------------------
local function decoded_get(key)
    local img = decoded.map[key]
    if img then
        for i, k in ipairs(decoded.order) do
            if k == key then
                table.remove(decoded.order, i)
                break
            end
        end
        decoded.order[#decoded.order + 1] = key
    end
    return img
end

local function decoded_put(key, img)
    decoded.map[key] = img
    decoded.order[#decoded.order + 1] = key
    while #decoded.order > math.max(1, M.config.cache_size) do
        decoded.map[table.remove(decoded.order, 1)] = nil
    end
end

local function start_load(view)
    cancel_build(view)
    if view.loader then
        view.loader.cancel()
        view.loader = nil
    end

    view.gen = view.gen + 1
    local gen = view.gen
    local path = view.path

    local stat = (vim.uv or vim.loop).fs_stat(path)
    local key = path .. ":" .. (stat and (stat.mtime.sec .. ":" .. stat.mtime.nsec .. ":" .. stat.size) or "?")

    local img = decoded_get(key)
    if img then
        view.img = img
        render(view, true)
        return
    end

    set_lines(view.buf, { "Loading " .. vim.fn.fnamemodify(path, ":t") .. " ..." })

    local cw = cell_dims()
    local opts = {
        max_frames = M.config.max_frames,
        svg_width = math.min(4096, math.max(1024, (view.win and vim.api.nvim_win_is_valid(view.win)
            and vim.api.nvim_win_get_width(view.win) or 100) * cw)),
        commands = M.config.backends,
    }

    view.loader = decode.load(path, opts, function(result, err)
        if view.gen ~= gen or views[view.buf] ~= view then
            return
        end
        view.loader = nil

        if not result then
            set_lines(view.buf, { "Cannot display image:", tostring(err) })
            notify("Cannot display " .. vim.fn.fnamemodify(path, ":t") .. ": " .. tostring(err), vim.log.levels.ERROR)
            return
        end

        decoded_put(key, result)
        view.img = result
        if result.truncated then
            notify("Animation truncated to " .. #(result.frames or {}) .. " frames", vim.log.levels.WARN)
        end
        render(view, true)
    end)
end

---------------------------------------------------------------------------
-- Closing
---------------------------------------------------------------------------
local function close_view(view, opts)
    opts = opts or {}
    local buf = view.buf

    views[buf] = nil
    view.gen = view.gen + 1

    if view.loader then
        view.loader.cancel()
        view.loader = nil
    end
    cancel_build(view)

    for _, entry in pairs(view.cache) do
        drop_entry(entry)
    end
    view.cache, view.order, view.active = {}, {}, nil

    local win = view.win
    for w in pairs(vim.deepcopy(view.wins)) do
        detach_window(view, w)
    end

    if opts.buffer_gone or not vim.api.nvim_buf_is_valid(buf) then
        return
    end

    if view.prev_buf and vim.api.nvim_buf_is_valid(view.prev_buf) then
        -- The preview lived in its own scratch buffer: restore the old one.
        for _, w in ipairs(vim.fn.win_findbuf(buf)) do
            pcall(vim.api.nvim_win_set_buf, w, view.prev_buf)
        end
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    else
        set_lines(buf, { "Image closed. Use :ImageView to display it again." })
    end

    if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.cmd, "redraw!")
    end
end

local function current_view()
    local buf = vim.api.nvim_get_current_buf()
    if views[buf] then
        return views[buf]
    end
    -- Fall back to any visible preview.
    for _, v in pairs(views) do
        if find_window(v.buf) then
            return v
        end
    end
    return next(views) and select(2, next(views)) or nil
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------
function M.is_preview(buf)
    return views[buf] ~= nil
end

function M.close(buf)
    if buf and views[buf] then
        close_view(views[buf])
        return
    end

    local cur = views[vim.api.nvim_get_current_buf()]
    if cur then
        close_view(cur)
        return
    end

    for _, v in pairs(vim.deepcopy(views)) do
        if views[v.buf] then
            close_view(views[v.buf])
        end
    end
end

function M.show(path, source_buf)
    if not kitty.probably_supported() then
        warn_once(
            "term",
            "This terminal does not look like it supports the Kitty graphics protocol "
                .. "(TERM=" .. tostring(vim.env.TERM) .. "). Images may not appear."
        )
    end

    source_buf = (source_buf and vim.api.nvim_buf_is_valid(source_buf)) and source_buf
        or vim.api.nvim_get_current_buf()

    path = path or vim.api.nvim_buf_get_name(source_buf)
    if not path or path == "" then
        notify("No image path provided", vim.log.levels.ERROR)
        return
    end

    path = vim.fn.fnamemodify(vim.fn.expand(path), ":p")

    if vim.fn.filereadable(path) == 0 then
        notify("Image not found: " .. path, vim.log.levels.ERROR)
        return
    end

    local win = find_window(source_buf)
    if not win then
        notify("Image buffer is not visible", vim.log.levels.ERROR)
        return
    end

    local source_name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(source_buf), ":p")
    local target, prev_buf

    if source_name == path then
        target = source_buf
    else
        target = vim.api.nvim_create_buf(false, true)
        pcall(vim.api.nvim_buf_set_name, target, "KittyImage://" .. vim.fn.fnamemodify(path, ":t"))
        vim.bo[target].bufhidden = "wipe"
        prev_buf = source_buf
        vim.api.nvim_win_set_buf(win, target)
    end

    if views[target] then
        local old = views[target]
        prev_buf = prev_buf or old.prev_buf
        close_view(old, { buffer_gone = true })
    end

    prepare_buffer(target)

    local view = {
        buf = target, path = path, win = win, prev_buf = prev_buf,
        scaling = M.config.scaling, filter_memory = nil,
        gen = 0, cache = {}, order = {}, wins = {}, fresh = true,
    }
    views[target] = view

    attach_window(view, win)
    start_load(view)
end

local function set_scaling(mode)
    local view = current_view()
    if not view then
        notify("No image is open", vim.log.levels.WARN)
        return
    end

    if mode == "original" then
        view.scaling = "original"
    else
        view.scaling = mode
        view.filter_memory = mode
    end

    if view.img then
        render(view)
    end
end

function M.fit()
    local view = current_view()
    if not view then
        notify("No image is open", vim.log.levels.WARN)
        return
    end
    local m = view.filter_memory or (M.config.scaling ~= "original" and M.config.scaling or "bilinear")
    set_scaling(m)
end

function M.original()
    set_scaling("original")
end

--- Nearest-neighbour mode: pixel art stays perfectly sharp.
function M.pixel()
    set_scaling("nearest")
end

function M.bilinear()
    set_scaling("bilinear")
end

function M.toggle(path)
    if views[vim.api.nvim_get_current_buf()] then
        M.close()
    else
        M.show(path)
    end
end

--- Re-render everything (e.g. after changing options).
function M.refresh()
    cell_cache = nil
    for _, view in pairs(views) do
        if view.img then
            render(view)
        end
    end
end

---------------------------------------------------------------------------
-- Autocommands
---------------------------------------------------------------------------
local resize_timer

local function schedule_refresh()
    if not M.config.auto_resize then
        return
    end

    if resize_timer then
        resize_timer:stop()
    else
        resize_timer = (vim.uv or vim.loop).new_timer()
    end

    resize_timer:start(M.config.debounce, 0, vim.schedule_wrap(function()
        cell_cache = nil
        for _, view in pairs(views) do
            if view.img and view.scaling ~= "original" or (view.img and M.config.center) then
                render(view)
            end
        end
    end))
end

local function glob_for(ext)
    return "*." .. ext:gsub("%a", function(c)
        return "[" .. c:lower() .. c:upper() .. "]"
    end)
end

local function register_autocmds()
    local group = vim.api.nvim_create_augroup(AUGROUP, { clear = true })

    local patterns = {}
    for _, ext in ipairs(M.config.extensions) do
        patterns[#patterns + 1] = glob_for(ext)
    end

    -- Never read image files as text: the buffer is created by us instead.
    if #patterns > 0 then
        vim.api.nvim_create_autocmd("BufReadCmd", {
            group = group,
            pattern = patterns,
            desc = "Preview image files",
            callback = function(args)
                local buf = args.buf
                local path = vim.fn.fnamemodify(args.file, ":p")

                prepare_buffer(buf)
                vim.bo[buf].bufhidden = "hide"

                if not M.config.auto_open then
                    set_lines(buf, { "Image file: " .. vim.fn.fnamemodify(path, ":t"), "Use :ImageView to display it." })
                    return
                end

                set_lines(buf, { "Loading " .. vim.fn.fnamemodify(path, ":t") .. " ..." })

                local function go()
                    if vim.api.nvim_buf_is_valid(buf) and find_window(buf) then
                        M.show(path, buf)
                    end
                end

                if vim.v.vim_did_enter == 1 then
                    vim.schedule(go)
                else
                    vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = function() vim.schedule(go) end })
                end
            end,
        })
    end

    vim.api.nvim_create_autocmd("BufWinEnter", {
        group = group,
        callback = function(args)
            local view = views[args.buf]
            if view then
                local win = vim.api.nvim_get_current_win()
                if vim.api.nvim_win_get_buf(win) == args.buf then
                    attach_window(view, win)
                    if view.img then
                        vim.schedule(function()
                            if views[args.buf] == view then
                                render(view, view.dirty)
                            end
                        end)
                    end
                end
            end
        end,
    })

    vim.api.nvim_create_autocmd("BufWinLeave", {
        group = group,
        callback = function(args)
            local view = views[args.buf]
            if view then
                detach_window(view, vim.api.nvim_get_current_win())
            end
        end,
    })

    vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
        group = group,
        callback = function(args)
            local view = views[args.buf]
            if view then
                close_view(view, { buffer_gone = true })
            end
        end,
    })

    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
        group = group,
        callback = schedule_refresh,
    })

    vim.api.nvim_create_autocmd("ColorScheme", {
        group = group,
        callback = function()
            -- Colorschemes clear highlight groups; the image IDs live in them.
            for _, view in pairs(views) do
                for _, entry in pairs(view.cache) do
                    for _, t in ipairs(entry.tiles) do
                        define_hl(t.id)
                    end
                end
                if view.building then
                    for _, t in ipairs(view.building.tiles) do
                        define_hl(t.id)
                    end
                end
            end
        end,
    })

    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = group,
        callback = function()
            for _, view in pairs(vim.deepcopy(views)) do
                if views[view.buf] then
                    close_view(views[view.buf], { buffer_gone = true })
                end
            end
        end,
        desc = "Clean up Kitty images",
    })
end

function M.setup(opts)
    M.config = vim.tbl_deep_extend("force", M.config, opts or {})

    if opts and opts.extensions then
        M.config.extensions = opts.extensions -- replace, don't merge lists
    end
    if opts and opts.diacritics then
        M.config.diacritics = opts.diacritics
    end

    kitty.config.tmux = M.config.tmux

    -- Truecolor is required to encode the 24-bit image ID.
    vim.o.termguicolors = true

    register_autocmds()
end

return M
