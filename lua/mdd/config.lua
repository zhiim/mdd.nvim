local M = {}

---@class MddKeymaps
---@field scroll_down string|string[]|false
---@field scroll_up string|string[]|false
---@field half_page_down string|string[]|false
---@field half_page_up string|string[]|false
---@field page_down string|string[]|false
---@field page_up string|string[]|false
---@field top string|string[]|false
---@field bottom string|string[]|false
---@field scroll_left string|string[]|false
---@field scroll_right string|string[]|false
---@field redraw string|string[]|false
---@field toggle_sync string|string[]|false
---@field close string|string[]|false

---@class MddConfig
---@field mdd_bin string
---@field python_bin string
---@field split_ratio number
---@field sync_scroll boolean
---@field sync_debounce_ms number
---@field resize_debounce_ms number
---@field theme "nvim"|"auto"|"dark"|"light"
---@field cell_width number
---@field cell_height number
---@field tmux_passthrough "auto"|boolean
---@field winbar boolean
---@field toggle_render_markdown boolean
---@field keymaps MddKeymaps

M.defaults = {
  mdd_bin = 'mdd',
  python_bin = 'python3',
  split_ratio = 0.5,
  sync_scroll = true,
  sync_debounce_ms = 40,
  resize_debounce_ms = 120,
  theme = 'nvim',
  cell_width = 0,
  cell_height = 0,
  tmux_passthrough = 'auto',
  winbar = true,
  toggle_render_markdown = true,
  keymaps = {
    scroll_down = { 'j', '<Down>', '<C-e>' },
    scroll_up = { 'k', '<Up>', '<C-y>' },
    half_page_down = { 'd', '<C-d>' },
    half_page_up = { 'u', '<C-u>' },
    page_down = { '<Space>', '<PageDown>', '<C-f>' },
    page_up = { '<PageUp>', '<C-b>' },
    top = { 'gg', '<Home>' },
    bottom = { 'G', '<End>' },
    scroll_left = { 'h', '<Left>' },
    scroll_right = { 'l', '<Right>' },
    redraw = 'r',
    toggle_sync = 's',
    close = 'q',
  },
}

---@type MddConfig
M.options = vim.deepcopy(M.defaults)

---@param opts? table
---@return MddConfig
function M.setup(opts)
  M.options = vim.tbl_deep_extend('force', vim.deepcopy(M.defaults), opts or {})
  if M.options.split_ratio <= 0.1 or M.options.split_ratio >= 0.9 then
    M.options.split_ratio = 0.5
  end
  return M.options
end

---@return MddConfig
function M.get()
  return M.options
end

return M
