# mdd.nvim

Split-screen Markdown preview in a new Neovim tab powered by [mddog (`mdd`)](https://github.com/qu8n/mddog): Markdown source on the left, high-fidelity `mdd` rendered preview on the right (real heading sizes, GFM tables, syntax-highlighted code blocks, LaTeX math, Mermaid diagrams, and more).

## How It Works

Because `mdd` renders via the **Kitty Graphics Protocol** and Neovim's built-in `:terminal` (`libvterm`) strips graphics escape sequences, `mdd.nvim` uses a **native Neovim tab split + PTY graphics bridge**:

- The right-hand preview is a real Neovim window inside a dedicated tab — supporting arbitrary splits, window resizing, automatic hiding on `TabLeave`, and instant zero-cost restoration on `TabEnter`.
- A zero-dependency Python 3 (stdlib-only) PTY bridge runs `mdd` in the background and forwards Kitty Graphics Protocol payloads positioned to the preview window's exact coordinates and HiDPI cell pixel size.
- Works with **Kitty**, **WezTerm**, **Ghostty**, **iTerm2**, as well as nested **tmux** (automatic DCS passthrough) and **Zellij**.

## Features

- **Native Neovim colorscheme sync**: Automatically generates an isolated `mddog` CSS theme from your active Neovim colorscheme (and live-reloads on `:colorscheme`).
- **Crisp HiDPI rendering**: Queries real terminal cell pixel dimensions (`TIOCGWINSZ`) directly from Neovim so images render at 1:1 physical resolution, and re-renders automatically when terminal font size changes.
- **Proportional scroll sync + free control**: Smoothly syncs vertical scrolling from the left source window across multi-tile documents while allowing full manual navigation inside the right preview window.
- **Native live reload on save**: Reuses `mdd`'s built-in file watcher — saving (`:w`) updates the preview with zero temporary Markdown files.
- **Optional `render-markdown.nvim` integration**: Automatically toggles `render-markdown.nvim` when entering the preview tab and restores its previous state when leaving or closing.

## Requirements

1. **Neovim** >= 0.9 (0.10+ recommended for native `nvim_ui_send`)
2. **`mdd`** ([qu8n/mddog](https://github.com/qu8n/mddog)) in your `$PATH`
3. **Python 3** (standard library only, no third-party packages required)
4. A terminal supporting the Kitty Graphics Protocol (Kitty, WezTerm, Ghostty, iTerm2)

### tmux Note

If you run Neovim inside **tmux**, enable passthrough in `~/.tmux.conf`:

```tmux
set -g allow-passthrough on
```

## Installation

### lazy.nvim

```lua
{
  "zhiim/mdd.nvim", -- or your GitHub repo
  cmd = { "MddPreview", "MddClose", "MddToggle", "MddSyncToggle", "MddRedraw" },
  opts = {
    -- All options below are defaults
    mdd_bin = "mdd",
    python_bin = "python3",
    split_ratio = 0.5,             -- Right preview window width fraction
    sync_scroll = true,            -- Sync right preview scroll with left source window
    sync_debounce_ms = 40,
    resize_debounce_ms = 120,
    theme = "nvim",                -- "nvim" (match Neovim colorscheme) | "auto" | "dark" | "light"
    cell_width = 0,                -- 0 = auto-detect terminal cell pixel width
    cell_height = 0,               -- 0 = auto-detect terminal cell pixel height
    tmux_passthrough = "auto",     -- "auto" | true | false
    winbar = true,                 -- Show status, scroll %, and sync indicator in preview winbar
    toggle_render_markdown = true, -- Toggle render-markdown.nvim in preview tab and restore on exit
  },
}
```

## Commands

No global keymaps are bound by default. Closing the preview window with `:MddClose` leaves the source window and any other splits in the tab untouched.

| Command              | Description                                                                    |
| -------------------- | ------------------------------------------------------------------------------ |
| `:MddPreview [file]` | Open a new tab with Markdown source on the left and `mdd` preview on the right |
| `:MddClose`          | Close the `mdd` preview window in the current tab and free graphics            |
| `:MddToggle [file]`  | Toggle `mdd` preview for the current tab                                       |
| `:MddSyncToggle`     | Toggle proportional scroll sync on/off                                         |
| `:MddRedraw`         | Force re-placement of the current tab's preview image                          |

## Preview Keymaps

Buffer-local normal-mode keymaps active inside the right preview window:

| Key                                | Action                                                                                                                            |
| ---------------------------------- | --------------------------------------------------------------------------------------------------------------------------------- |
| `j` / `<Down>` / `<C-e>`           | Scroll down one line                                                                                                              |
| `k` / `<Up>` / `<C-y>`             | Scroll up one line                                                                                                                |
| `d` / `<C-d>`                      | Scroll down half a page                                                                                                           |
| `u` / `<C-u>`                      | Scroll up half a page                                                                                                             |
| `<Space>` / `<PageDown>` / `<C-f>` | Page down                                                                                                                         |
| `<PageUp>` / `<C-b>`               | Page up                                                                                                                           |
| `gg` / `<Home>`                    | Jump to top                                                                                                                       |
| `G` / `<End>`                      | Jump to bottom                                                                                                                    |
| `h` / `<Left>`, `l` / `<Right>`    | Scroll wide tables / code blocks horizontally                                                                                     |
| `s`                                | Toggle scroll sync                                                                                                                |
| `r`                                | Redraw preview                                                                                                                    |
| `q`                                | Close the current preview tab (works in both left source and right preview windows of the preview tab; other tabs are unaffected) |
| Mouse wheel                        | Scroll preview up / down                                                                                                          |

## Tests

```bash
python3 tests/test_bridge.py
luajit tests/test_lua.lua
```
