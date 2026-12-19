# kitty-image.nvim

View images **inside Neovim buffers** using the [Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/).

Open a `.png`, `.jpg`, `.gif`, ... like any other file and it is displayed in the window, no external viewer needed.

Its main feature is **genuine nearest-neighbour scaling**: pixel art stays perfectly sharp.

![nearest vs bilinear](assets/nearest-vs-bilinear.png)

*The same 16×16 sprite (`assets/example.png`) enlarged with bilinear scaling (left) and with this plugin's nearest-neighbour mode (right).*

## Features

- **Sharp pixel art.** The image is resampled to exact terminal pixels *before* it is sent to Kitty, so the terminal never rescales (and never blurs) it. Every output pixel is an exact copy of an input pixel; enlargements use whole-number factors by default.
- **Three scaling modes:** `nearest`, `bilinear` (area averaging when shrinking, alpha-premultiplied), and `original` (1:1, scroll if bigger than the window).
- **Many formats**, most decoded in pure Lua (see table below), the rest through an optional converter.
- **Opens like a normal file.** Image buffers never show binary garbage; the file is never read as text.
- **Animated GIFs** play using Kitty's native animation (no Neovim timers).
- **Doesn't block Neovim.** Decoding and resizing run in small time slices.
- **Real buffer content.** Images are drawn with Unicode placeholders, so scrolling, splits, tabs and window switching just work.
- **Auto resize** when the window or terminal changes size; results are cached so going back to a previous size is instant.
- **SSH / `kitten ssh` friendly.** Pixel data is sent inline (never as a local file path) and zlib-compressed when `libz` is available.
- **tmux** passthrough support.

## Requirements

- Neovim **0.9+** built with **LuaJIT** (every official build is; 0.11+ recommended).
- A terminal that supports the Kitty graphics protocol *with Unicode placeholders*: [Kitty](https://sw.kovidgoyal.net/kitty/), Ghostty, ...
- Optional: `libz` (almost always installed) to compress images before sending them. Optional converters for WebP / AVIF / SVG (see below).

## Installation

### lazy.nvim

```lua
{
  "bash-mobarmeg/kitty-image.nvim",
  opts = {
    scaling = "nearest", -- or "bilinear" (default) / "original"
  },
}
```

### packer.nvim

```lua
use({
  "bash-mobarmeg/kitty-image.nvim",
  config = function()
    require("kitty_image").setup({ scaling = "nearest" })
  end,
})
```

No setup call is required; the defaults work out of the box.

## Usage

Just open an image:

```vim
nvim sprite.png
:e photo.jpg
```

| Command | Description |
| --- | --- |
| `:ImageView [path]` | Display an image (current buffer's file if no path is given) |
| `:ImageClose` | Close the preview and free the terminal memory |
| `:ImageToggle [path]` | Toggle the preview |
| `:ImagePixel` | **Nearest-neighbour** scaling (sharp pixel art) |
| `:ImageBilinear` | Smooth scaling |
| `:ImageFit` | Fit to the window (uses the last smooth/nearest choice) |
| `:ImageOriginal` | 1:1 pixels, no scaling (scroll if it doesn't fit) |
| `:ImageRefresh` | Re-render all previews |

Lua API: `show(path)`, `close()`, `toggle(path)`, `fit()`, `original()`, `pixel()`, `bilinear()`, `refresh()`, `is_preview(buf)`, `setup(opts)`.

## Supported formats

| Format | How it is decoded |
| --- | --- |
| PNG | Pure Lua: all color types and bit depths, interlaced (Adam7), transparency |
| JPEG / JPG | Pure Lua: baseline **and progressive**, any chroma subsampling, restart markers, grayscale, CMYK/YCCK, EXIF orientation |
| GIF | Pure Lua: transparency, interlacing, disposal methods, **animation** |
| BMP | Pure Lua: 1/4/8/16/24/32 bpp, RLE4/RLE8, bitfields |
| ICO / CUR | Pure Lua (PNG and BMP entries, picks the largest) |
| TIFF | Pure Lua for uncompressed / PackBits / Deflate, 8 and 16 bit, strips. Other variants (LZW, tiled, ...) use a converter |
| WebP | Needs a converter (not decoded in Lua) |
| AVIF | Needs a converter (not decoded in Lua) |
| SVG | Needs a converter (not decoded in Lua) |

**Converters** (optional) are only used for the formats marked above, or when a pure Lua decoder rejects a file. The first one found is used:

`dwebp`, `magick` / `convert` (ImageMagick), `ffmpeg`, `vips`, `rsvg-convert`, `inkscape`, `avifdec`, `heif-convert`, or `python3` with Pillow.

If none is installed you get a clear error naming what to install.

Not supported: 12-bit / arithmetic-coded / lossless JPEG (falls back to a converter), animated WebP/AVIF (first frame only).

> SVG files are **not** opened as images automatically, so you can still edit them as text. Use `:ImageView file.svg`, or add `"svg"` to `extensions`.

## Configuration

All options with their defaults:

```lua
require("kitty_image").setup({
  -- Maximum size in terminal cells. nil = the window size.
  width = nil,
  max_height = nil,

  auto_open = true,     -- preview images when they are opened as files
  auto_resize = true,   -- re-render when the window/terminal is resized

  scaling = "bilinear", -- "nearest" | "bilinear" | "original"
  integer_scale = true, -- nearest: enlarge by whole-number factors only
  upscale = true,       -- enlarge images smaller than the window
  center = true,        -- center the image in the window

  -- Cell size in pixels, only needed when the terminal doesn't report it
  -- (some SSH setups). Leave nil to autodetect.
  cell_width = nil,
  cell_height = nil,

  compress = true,      -- zlib-compress pixel data (needs libz)
  animate = true,       -- play animated GIFs
  max_frames = 200,     -- animation frames to keep

  cache_size = 3,       -- decoded images / transmitted sizes kept in memory
  debounce = 100,       -- ms to wait after a resize before re-rendering
  tmux = true,          -- wrap escape sequences for tmux passthrough

  -- File extensions that are previewed automatically.
  extensions = { "png", "jpg", "jpeg", "jpe", "jfif", "gif", "webp", "bmp",
                 "tif", "tiff", "ico", "cur", "avif" },

  backends = nil,       -- override converter commands (see lua/kitty_image/backend.lua)
  diacritics = nil,     -- full Kitty row/column diacritic list (see Notes)
  notify_display = false,
})
```

## How it works

1. The file is decoded to RGBA pixels (in coroutine slices, so the UI stays responsive).
2. The image is resampled to **exactly** `columns × cell_width` by `rows × cell_height` pixels, using nearest or bilinear scaling, and padded with transparency to whole cells.
3. The pixels are sent to Kitty once as a *virtual placement* (`a=T,U=1`, direct transmission, optionally zlib-compressed).
4. The buffer is filled with Kitty **Unicode placeholder** characters. The image ID is encoded in each placeholder's foreground color via a highlight group, so Kitty draws the image wherever those characters are on screen.

Because the image is sent at the exact on-screen pixel size, the terminal draws it 1:1 and nothing is interpolated behind your back.

Large images are split into tiles of at most 24×24 cells, each its own Kitty image (the placeholder protocol needs a diacritic per row/column and the plugin ships 24 of them).

## Notes and limitations

- **Cell size:** read from the terminal. If it can't be detected a warning is shown and 10×20 pixels is assumed; set `cell_width` / `cell_height` for pixel-perfect output.
- **Diacritics:** only the first 24 of Kitty's 297 row/column diacritics are built in, hence the tiling. You can pass the full list from Kitty's `gen/rowcolumn-diacritics.txt` as `diacritics = { 0x0305, ... }` to use bigger tiles.
- **tmux** needs `set -g allow-passthrough on`.
- **JPEG chroma upsampling** repeats chroma samples (like many simple decoders) rather than interpolating, so hard colour edges in 4:2:0 JPEGs can differ slightly from libjpeg.
- The terminal must support Unicode placeholders; plain Kitty-protocol support is not enough.

## Troubleshooting

| Problem | What to check |
| --- | --- |
| Nothing is drawn, just odd characters | Your terminal doesn't support Unicode placeholders. Try Kitty or Ghostty. |
| `module 'kitty_image.xxx' not found` | A file is missing from the install. All files in `lua/kitty_image/` (including `decode/`) are required. |
| WebP / AVIF / SVG error | Install one of the converters listed above. |
| Slightly soft image in nearest mode | Set `cell_width` / `cell_height` to your real cell size in pixels. |
| Image doesn't show in tmux | Enable `allow-passthrough`. |

## Development notes

The pure Lua decoders and scalers were checked against Pillow-generated reference images (PNG, GIF, BMP, ICO, TIFF match pixel for pixel; JPEG within normal decoder tolerance), and nearest-neighbour output was verified to be byte-identical to a reference nearest resize.

## Contributing

Contributions are welcome!

If you find a bug, have an idea for an improvement, or want to add a feature, feel free to:

- Open an issue to report bugs or suggest features.
- Submit a pull request with improvements or fixes.
- Share feedback and ideas to help make the plugin better.

Please make sure your changes are tested before submitting a pull request.

## Support

If you encounter problems or have questions:

- [Open an issue on GitHub](https://github.com/bash-mobarmeg/kitty-image.nvim/issues).
- Include your Neovim version, terminal emulator, and relevant error messages when reporting bugs.

## Acknowledgements

- [Kitty](https://sw.kovidgoyal.net/kitty/) for the Graphics Protocol.
- [Neovim](https://neovim.io/) for its extensible Lua API.

## License

MIT License

Free and open source. Anyone can use, copy, modify, distribute, and share this plugin, including for commercial purposes.

See the [LICENSE](LICENSE) file for the full license text.

