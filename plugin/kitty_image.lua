if vim.g.loaded_kitty_image then
    return
end

vim.g.loaded_kitty_image = true

if vim.fn.has("nvim-0.9") == 0 then
    vim.notify("kitty-image.nvim requires Neovim 0.9 or newer", vim.log.levels.ERROR)
    return
end

if not jit then
    vim.notify("kitty-image.nvim requires a LuaJIT build of Neovim", vim.log.levels.ERROR)
    return
end

local image = require("kitty_image")

image.setup({})

local function optional_path(opts)
    return opts.args ~= "" and opts.args or nil
end

-- Open image.
vim.api.nvim_create_user_command("ImageView", function(opts)
    image.show(optional_path(opts))
end, {
    nargs = "?",
    complete = "file",
    desc = "Display image",
})

-- Close image.
vim.api.nvim_create_user_command("ImageClose", function()
    image.close()
end, {
    desc = "Close image preview",
})

-- Toggle image.
vim.api.nvim_create_user_command("ImageToggle", function(opts)
    image.toggle(optional_path(opts))
end, {
    nargs = "?",
    complete = "file",
    desc = "Toggle image preview",
})

-- Fit image to the window.
vim.api.nvim_create_user_command("ImageFit", function()
    image.fit()
end, {
    desc = "Fit image to window",
})

-- Original image size.
vim.api.nvim_create_user_command("ImageOriginal", function()
    image.original()
end, {
    desc = "Original image size",
})

-- Nearest-neighbour (pixel art) mode.
vim.api.nvim_create_user_command("ImagePixel", function()
    image.pixel()
end, {
    desc = "Nearest-neighbour scaling for pixel art",
})

-- Smooth scaling.
vim.api.nvim_create_user_command("ImageBilinear", function()
    image.bilinear()
end, {
    desc = "Smooth (bilinear / area) scaling",
})

-- Re-render all previews.
vim.api.nvim_create_user_command("ImageRefresh", function()
    image.refresh()
end, {
    desc = "Re-render image previews",
})
