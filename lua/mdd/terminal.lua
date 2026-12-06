local config = require 'mdd.config'

local M = {}

local ESC = '\27'
local tty_handle = nil
local ffi_initialized = false
local ffi_mod = nil

local function init_ffi()
  if ffi_initialized then
    return ffi_mod
  end
  ffi_initialized = true
  local ok, ffi = pcall(require, 'ffi')
  if not ok then
    return nil
  end
  pcall(
    ffi.cdef,
    [[
    struct mdd_winsize {
      unsigned short ws_row;
      unsigned short ws_col;
      unsigned short ws_xpixel;
      unsigned short ws_ypixel;
    };
    int ioctl(int fd, unsigned long request, ...);
  ]]
  )
  ffi_mod = ffi
  return ffi_mod
end

---Detect terminal cell pixel dimensions directly from Neovim's controlling TTY
---via TIOCGWINSZ (avoids jobstart detaching /dev/tty and losing HiDPI pixel size).
---@return number cell_w, number cell_h
function M.get_cell_size()
  local cfg = config.get()
  local cfg_w = tonumber(cfg.cell_width) or 0
  local cfg_h = tonumber(cfg.cell_height) or 0
  if cfg_w > 0 and cfg_h > 0 then
    return cfg_w, cfg_h
  end

  local ffi = init_ffi()
  if ffi then
    local tiocgwinsz = (ffi.os == 'OSX' or ffi.os == 'BSD') and 0x40087468
      or 0x5413
    local ws = ffi.new 'struct mdd_winsize'
    for _, fd in ipairs { 1, 0, 2 } do
      local ok, rc = pcall(ffi.C.ioctl, fd, tiocgwinsz, ws)
      if
        ok
        and rc == 0
        and ws.ws_col > 0
        and ws.ws_row > 0
        and ws.ws_xpixel > 0
        and ws.ws_ypixel > 0
      then
        local cw = math.max(4, math.floor(ws.ws_xpixel / ws.ws_col + 0.5))
        local ch = math.max(8, math.floor(ws.ws_ypixel / ws.ws_row + 0.5))
        return cfg_w > 0 and cfg_w or cw, cfg_h > 0 and cfg_h or ch
      end
    end
  end

  -- Return 0, 0 so mdd_bridge.py can still try its own fallback probe
  return cfg_w, cfg_h
end

---@return { in_tmux: boolean, in_zellij: boolean, is_kitty: boolean, is_wezterm: boolean, term_program: string }
function M.detect_env()
  local env = vim.env or {}
  local tmux = env.TMUX
  local zellij = env.ZELLIJ
  local term_program = env.TERM_PROGRAM or ''
  return {
    in_tmux = tmux ~= nil and tmux ~= '',
    in_zellij = zellij ~= nil and zellij ~= '',
    is_kitty = (env.KITTY_WINDOW_ID ~= nil and env.KITTY_WINDOW_ID ~= '')
      or (env.TERM or ''):find('kitty', 1, true) ~= nil,
    is_wezterm = term_program == 'WezTerm'
      or (env.WEZTERM_PANE ~= nil and env.WEZTERM_PANE ~= ''),
    term_program = term_program,
  }
end

---@return boolean
function M.should_use_tmux_passthrough()
  local opt = config.get().tmux_passthrough
  if type(opt) == 'boolean' then
    return opt
  end
  return M.detect_env().in_tmux
end

---Wrap an escape sequence in tmux DCS passthrough.
---@param seq string
---@return string
function M.wrap_tmux(seq)
  local doubled = seq:gsub(ESC, ESC .. ESC)
  return ESC .. 'Ptmux;' .. doubled .. ESC .. '\\'
end

---Format a Kitty Graphics Protocol APC sequence (with optional tmux passthrough).
---@param apc_seq string
---@return string
function M.format_apc(apc_seq)
  if M.should_use_tmux_passthrough() then
    return M.wrap_tmux(apc_seq)
  end
  return apc_seq
end

---Write raw bytes to the outer terminal.
---@param data string
function M.write_raw(data)
  if not data or data == '' then
    return
  end
  if vim.api and vim.api.nvim_ui_send then
    pcall(vim.api.nvim_ui_send, data)
    return
  end
  if not tty_handle then
    local f = io.open('/dev/tty', 'wb')
    if f then
      tty_handle = f
    end
  end
  if tty_handle then
    tty_handle:write(data)
    tty_handle:flush()
    return
  end
  if vim.fn and vim.v and vim.v.stderr then
    pcall(vim.fn.chansend, vim.v.stderr, data)
  end
end

---Transmit chunked Kitty Graphics APC sequences to the outer terminal.
---@param chunks string[]
function M.transmit_chunks(chunks)
  if not chunks or #chunks == 0 then
    return
  end
  local out = {}
  local use_tmux = M.should_use_tmux_passthrough()
  for i = 1, #chunks do
    local chunk = chunks[i]
    out[i] = use_tmux and M.wrap_tmux(chunk) or chunk
  end
  M.write_raw(table.concat(out))
end

---Place a previously transmitted Kitty image at 1-based screen coordinates.
---@param screen_row number 1-based terminal row
---@param screen_col number 1-based terminal col
---@param params string Kitty APC params (e.g. "a=p,i=38001,p=1,...,q=2")
function M.place_image(screen_row, screen_col, params)
  local row = math.max(1, math.floor(screen_row))
  local col = math.max(1, math.floor(screen_col))
  local apc = M.format_apc(ESC .. '_G' .. params .. ESC .. '\\')
  -- Keep DECSC / CUP / DECRC outside tmux DCS so coordinates are pane-relative.
  local seq = ESC
    .. '7'
    .. string.format('%s[%d;%dH', ESC, row, col)
    .. apc
    .. ESC
    .. '8'
  M.write_raw(seq)
end

---Hide visible placement(s) of an image while keeping image data in terminal memory.
---@param img_id number
function M.hide_placement(img_id)
  if not img_id or img_id <= 0 then
    return
  end
  local apc =
    M.format_apc(string.format('%s_Ga=d,d=i,i=%d,q=2%s\\', ESC, img_id, ESC))
  M.write_raw(apc)
end

---Delete an image and free its memory in the outer terminal.
---@param img_id number
function M.delete_image(img_id)
  if not img_id or img_id <= 0 then
    return
  end
  local apc =
    M.format_apc(string.format('%s_Ga=d,d=I,i=%d,q=2%s\\', ESC, img_id, ESC))
  M.write_raw(apc)
end

---Forward a raw delete APC params string from mdd.
---@param params string
function M.send_delete_params(params)
  if not params or params == '' then
    return
  end
  local apc = M.format_apc(ESC .. '_G' .. params .. ESC .. '\\')
  M.write_raw(apc)
end

---Convert a 24-bit RGB integer (0xRRGGBB) to OSC 11 rgb:RRRR/GGGG/BBBB string.
---@param rgb number
---@return string
function M.rgb_to_osc11(rgb)
  local r = math.floor(rgb / 65536) % 256
  local g = math.floor(rgb / 256) % 256
  local b = rgb % 256
  return string.format('rgb:%02x%02x/%02x%02x/%02x%02x', r, r, g, g, b, b)
end

---Compute OSC 11 background color string for mdd theme detection.
---@param theme? "auto"|"dark"|"light"
---@return string
function M.get_osc11_bg(theme)
  local mode = theme or config.get().theme or 'auto'
  if mode == 'light' then
    return 'rgb:ffff/ffff/ffff'
  end
  if mode == 'dark' then
    return 'rgb:1e1e/1e1e/2e2e'
  end

  if vim.api and vim.api.nvim_get_hl then
    local ok, hl =
      pcall(vim.api.nvim_get_hl, 0, { name = 'Normal', link = false })
    if ok and hl and type(hl.bg) == 'number' then
      return M.rgb_to_osc11(hl.bg)
    end
  end

  if vim.o and vim.o.background == 'light' then
    return 'rgb:ffff/ffff/ffff'
  end
  return 'rgb:1e1e/1e1e/2e2e'
end

function M.close_tty()
  if tty_handle then
    pcall(function()
      tty_handle:close()
    end)
    tty_handle = nil
  end
end

return M
