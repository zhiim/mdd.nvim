local config = require 'mdd.config'

local M = {}

---Return 1-based terminal content origin (row, col) and (width, height) of a window.
---Accounts for winbar occupying the top row of nvim_win_get_position().
---@param win number
---@return { row: number, col: number, width: number, height: number }|nil
function M.get_window_geometry(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local pos = vim.api.nvim_win_get_position(win)
  local width = vim.api.nvim_win_get_width(win)
  local height = vim.api.nvim_win_get_height(win)
  local has_winbar = (vim.wo[win].winbar or '') ~= ''
  local row_1based = pos[1] + 1 + (has_winbar and 1 or 0)
  local col_1based = pos[2] + 1
  return {
    row = row_1based,
    col = col_1based,
    width = width,
    height = height,
  }
end

---Update the preview window winbar with status info from mdd.
---@param session table
function M.update_winbar(session)
  local cfg = config.get()
  if not cfg.winbar then
    return
  end
  if
    not session.preview_win
    or not vim.api.nvim_win_is_valid(session.preview_win)
  then
    return
  end

  local name = vim.fn.fnamemodify(session.file, ':t')
  local sync_label = session.sync_scroll and 'sync:ON' or 'sync:OFF'
  local pct = session.status_percent ~= nil
      and string.format('%d%%%%', session.status_percent)
    or '...'
  local bar = string.format(
    ' %%#Title#mdd%%#Normal# %s  %%=%s  [%s] ',
    name:gsub('%%', '%%%%'),
    pct,
    sync_label
  )
  vim.wo[session.preview_win].winbar = bar
end

---Create a new tab with the source buffer on the left and a blank preview window on the right.
---@param src_buf number
---@param filepath string
---@return { tab: number, src_win: number, preview_win: number, preview_buf: number }
function M.create_preview_tab(src_buf, filepath)
  local cfg = config.get()

  -- Open a new tab showing the source buffer on the left
  vim.cmd 'tabnew'
  local tab = vim.api.nvim_get_current_tabpage()
  local src_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(src_win, src_buf)

  -- Create right-hand vertical split for mdd preview
  vim.cmd 'botright vsplit'
  local preview_win = vim.api.nvim_get_current_win()

  local total_width = vim.o.columns
  local target_width =
    math.max(20, math.floor(total_width * (cfg.split_ratio or 0.5)))
  pcall(vim.api.nvim_win_set_width, preview_win, target_width)

  -- Create scratch preview buffer
  local preview_buf = vim.api.nvim_create_buf(false, true)
  local short_name = vim.fn.fnamemodify(filepath, ':t')
  pcall(
    vim.api.nvim_buf_set_name,
    preview_buf,
    string.format('mdd://%s [%d]', short_name, tab)
  )

  vim.bo[preview_buf].buftype = 'nofile'
  vim.bo[preview_buf].bufhidden = 'wipe'
  vim.bo[preview_buf].swapfile = false
  vim.bo[preview_buf].filetype = 'mdd_preview'
  vim.bo[preview_buf].modifiable = false

  vim.api.nvim_win_set_buf(preview_win, preview_buf)

  -- Keep preview window visually clean behind the Kitty graphics layer
  local wo = vim.wo[preview_win]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = 'no'
  wo.foldcolumn = '0'
  wo.cursorline = false
  wo.cursorcolumn = false
  wo.wrap = false
  wo.list = false
  wo.spell = false
  wo.colorcolumn = ''
  pcall(function()
    wo.statuscolumn = ''
  end)

  -- Focus back on the left Markdown source window so user can keep editing immediately
  vim.api.nvim_set_current_win(src_win)

  return {
    tab = tab,
    src_win = src_win,
    preview_win = preview_win,
    preview_buf = preview_buf,
  }
end

---Bind buffer-local interactive navigation keys on the preview buffer.
---@param buf number
---@param actions table<string, function>
function M.bind_preview_keymaps(buf, actions)
  local keymaps = config.get().keymaps or {}

  local function map_keys(spec, fn, desc)
    if not spec or spec == false then
      return
    end
    local keys = type(spec) == 'table' and spec or { spec }
    for _, lhs in ipairs(keys) do
      vim.keymap.set(
        'n',
        lhs,
        fn,
        { buffer = buf, silent = true, nowait = true, desc = desc }
      )
    end
  end

  map_keys(keymaps.scroll_down, function()
    actions.send_key 'j'
  end, 'mdd: scroll down')
  map_keys(keymaps.scroll_up, function()
    actions.send_key 'k'
  end, 'mdd: scroll up')
  map_keys(keymaps.half_page_down, function()
    actions.send_key 'd'
  end, 'mdd: half page down')
  map_keys(keymaps.half_page_up, function()
    actions.send_key 'u'
  end, 'mdd: half page up')
  map_keys(keymaps.page_down, function()
    actions.send_key ' '
  end, 'mdd: page down')
  map_keys(keymaps.page_up, function()
    actions.send_key '\2'
  end, 'mdd: page up')
  map_keys(keymaps.top, function()
    actions.send_key 'gg'
  end, 'mdd: scroll to top')
  map_keys(keymaps.bottom, function()
    actions.send_key 'G'
  end, 'mdd: scroll to bottom')
  map_keys(keymaps.scroll_left, function()
    actions.send_key 'h'
  end, 'mdd: scroll left')
  map_keys(keymaps.scroll_right, function()
    actions.send_key 'l'
  end, 'mdd: scroll right')
  map_keys(keymaps.redraw, function()
    actions.redraw()
  end, 'mdd: redraw preview')
  map_keys(keymaps.toggle_sync, function()
    actions.toggle_sync()
  end, 'mdd: toggle scroll sync')
  map_keys(keymaps.close, function()
    actions.close_tab()
  end, 'mdd: close preview tab')

  -- Mouse wheel support when hovering/focused on preview buffer
  vim.keymap.set('n', '<ScrollWheelDown>', function()
    actions.send_key 'jjj'
  end, { buffer = buf, silent = true })
  vim.keymap.set('n', '<ScrollWheelUp>', function()
    actions.send_key 'kkk'
  end, { buffer = buf, silent = true })
end

---Bind tab-scoped close keymap (default `q`) on the source buffer.
---Only closes the tab when the current tabpage is an active MDD preview tab;
---in all other tabs it falls through to the original key (e.g. macro recording).
---@param buf number
---@param is_preview_tab_fn fun(): boolean
---@param close_tab_fn fun()
---@return fun() unbind
function M.bind_source_close_keymap(buf, is_preview_tab_fn, close_tab_fn)
  local spec = (config.get().keymaps or {}).close
  if not spec or spec == false then
    return function() end
  end
  local keys = type(spec) == 'table' and spec or { spec }
  local bound = {}
  for _, lhs in ipairs(keys) do
    vim.keymap.set(
      'n',
      lhs,
      function()
        if is_preview_tab_fn() then
          vim.schedule(close_tab_fn)
          return ''
        end
        return lhs
      end,
      {
        buffer = buf,
        expr = true,
        silent = true,
        nowait = true,
        desc = 'mdd: close preview tab',
      }
    )
    bound[#bound + 1] = lhs
  end

  return function()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    for _, lhs in ipairs(bound) do
      pcall(vim.keymap.del, 'n', lhs, { buffer = buf })
    end
  end
end

return M
