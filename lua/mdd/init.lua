local bridge = require 'mdd.bridge'
local config = require 'mdd.config'
local sync = require 'mdd.sync'
local terminal = require 'mdd.terminal'
local theme = require 'mdd.theme'
local ui = require 'mdd.ui'

local M = {}

local uv = vim.uv or vim.loop

---@type table<number, table>  -- keyed by tabpage handle
local sessions = {}
local augroup = nil

local function notify(msg, level)
  vim.notify('[mdd.nvim] ' .. msg, level or vim.log.levels.INFO)
end

---Toggle render-markdown.nvim rendering when entering/leaving the preview tab.
---Tracks toggled state per session so original state is always restored cleanly.
---@param session table
---@param want_toggled boolean
local function set_render_markdown_toggled(session, want_toggled)
  if not session or not config.get().toggle_render_markdown then
    return
  end
  if session.rm_toggled == want_toggled then
    return
  end
  local ok, rm = pcall(require, 'render-markdown')
  if not ok or type(rm) ~= 'table' then
    return
  end

  local toggled = false
  if
    type(rm.buf_toggle) == 'function'
    and session.src_buf
    and vim.api.nvim_buf_is_valid(session.src_buf)
  then
    toggled = pcall(vim.api.nvim_buf_call, session.src_buf, rm.buf_toggle)
  elseif type(rm.toggle) == 'function' then
    toggled = pcall(rm.toggle)
  end

  if toggled then
    session.rm_toggled = want_toggled
  end
end

---@param session table
local function hide_session_graphics(session)
  if not session then
    return
  end
  for img_id, _ in pairs(session.image_ids) do
    terminal.hide_placement(img_id)
  end
  session.visible = false
end

---@param session table
local function free_session_graphics(session)
  if not session then
    return
  end
  for img_id, _ in pairs(session.image_ids) do
    terminal.delete_image(img_id)
  end
  session.image_ids = {}
  session.placements = {}
  session.visible = false
end

---@param session table
local function place_cached(session)
  if
    not session
    or not session.placements
    or next(session.placements) == nil
  then
    return
  end
  if vim.api.nvim_get_current_tabpage() ~= session.tab then
    return
  end
  local geom = ui.get_window_geometry(session.preview_win)
  if not geom then
    return
  end
  for _, p in pairs(session.placements) do
    terminal.place_image(
      geom.row + (p.row_offset or 0),
      geom.col + (p.col_offset or 0),
      p.params
    )
  end
  session.visible = true
  session.last_geom = geom
end

---@param session table
local function handle_layout_change(session)
  if not session or not session.bridge or not session.bridge.alive then
    return
  end
  if vim.api.nvim_get_current_tabpage() ~= session.tab then
    return
  end
  local geom = ui.get_window_geometry(session.preview_win)
  if not geom then
    return
  end

  local prev = session.last_geom
  local cw, ch = terminal.get_cell_size()
  local cell_changed = (cw > 0 and session.cell_w and cw ~= session.cell_w)
    or (ch > 0 and session.cell_h and ch ~= session.cell_h)
  local size_changed = not prev
    or (prev.width ~= geom.width)
    or (prev.height ~= geom.height)
    or cell_changed
  local pos_changed = not prev
    or (prev.row ~= geom.row)
    or (prev.col ~= geom.col)

  if not size_changed and pos_changed then
    -- Only window position shifted (e.g., user added a split in the tab): re-place immediately.
    hide_session_graphics(session)
    place_cached(session)
    return
  end

  if size_changed then
    if session.resize_timer then
      session.resize_timer:stop()
      session.resize_timer:close()
      session.resize_timer = nil
    end
    local timer = uv.new_timer()
    session.resize_timer = timer
    timer:start(
      config.get().resize_debounce_ms or 120,
      0,
      vim.schedule_wrap(function()
        if session.resize_timer == timer then
          timer:stop()
          timer:close()
          session.resize_timer = nil
        end
        if
          not sessions[session.tab]
          or not session.bridge
          or not session.bridge.alive
        then
          return
        end
        local latest = ui.get_window_geometry(session.preview_win)
        if not latest then
          return
        end
        local latest_cw, latest_ch = terminal.get_cell_size()
        if latest_cw > 0 then
          session.cell_w = latest_cw
        end
        if latest_ch > 0 then
          session.cell_h = latest_ch
        end
        session.last_geom = latest
        hide_session_graphics(session)
        session.bridge:resize(latest.width, latest.height, latest_cw, latest_ch)
      end)
    )
  end
end

---@param tab number
---@param close_win? boolean
local function cleanup_session(tab, close_win)
  local session = sessions[tab]
  if not session then
    return
  end
  sessions[tab] = nil

  sync.cancel(session)
  if session.resize_timer then
    pcall(function()
      session.resize_timer:stop()
      session.resize_timer:close()
    end)
    session.resize_timer = nil
  end

  if session.bridge then
    session.bridge:stop()
    session.bridge = nil
  end

  free_session_graphics(session)
  set_render_markdown_toggled(session, false)

  -- Remove buffer-local `q` close-tab keymap from source buffer if no other preview tab uses it.
  if session.unbind_src_close then
    local still_used = false
    for _, other in pairs(sessions) do
      if other.src_buf == session.src_buf then
        still_used = true
        break
      end
    end
    if not still_used then
      pcall(session.unbind_src_close)
    end
    session.unbind_src_close = nil
  end

  -- Only close the preview window itself; never close the source window or other splits.
  if
    close_win
    and session.preview_win
    and vim.api.nvim_win_is_valid(session.preview_win)
  then
    pcall(vim.api.nvim_win_close, session.preview_win, true)
  end
end

local function ensure_autocmds()
  if augroup then
    return
  end
  augroup = vim.api.nvim_create_augroup('MddNvim', { clear = true })

  vim.api.nvim_create_autocmd('TabLeave', {
    group = augroup,
    callback = function()
      local tab = vim.api.nvim_get_current_tabpage()
      local session = sessions[tab]
      if session then
        hide_session_graphics(session)
        set_render_markdown_toggled(session, false)
      end
    end,
  })

  vim.api.nvim_create_autocmd('TabEnter', {
    group = augroup,
    callback = function()
      local tab = vim.api.nvim_get_current_tabpage()
      local session = sessions[tab]
      if not session then
        return
      end
      set_render_markdown_toggled(session, true)
      vim.schedule(function()
        if not sessions[tab] or vim.api.nvim_get_current_tabpage() ~= tab then
          return
        end
        local geom = ui.get_window_geometry(session.preview_win)
        if not geom then
          return
        end
        if
          session.last_geom
          and (
            session.last_geom.width ~= geom.width
            or session.last_geom.height ~= geom.height
          )
        then
          handle_layout_change(session)
        else
          place_cached(session)
        end
      end)
    end,
  })

  vim.api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
    group = augroup,
    callback = function()
      local tab = vim.api.nvim_get_current_tabpage()
      local session = sessions[tab]
      if session then
        handle_layout_change(session)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'FocusGained', 'VimResume' }, {
    group = augroup,
    callback = function()
      local tab = vim.api.nvim_get_current_tabpage()
      local session = sessions[tab]
      if session then
        vim.schedule(function()
          place_cached(session)
        end)
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinClosed', {
    group = augroup,
    callback = function(args)
      local closed_win = tonumber(args.match)
      if not closed_win then
        return
      end
      for tab, session in pairs(sessions) do
        if session.preview_win == closed_win then
          cleanup_session(tab, false)
          return
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'WinScrolled', 'CursorMoved' }, {
    group = augroup,
    callback = function()
      local tab = vim.api.nvim_get_current_tabpage()
      local session = sessions[tab]
      if session then
        sync.schedule_sync(session, config.get().sync_debounce_ms)
      end
    end,
  })

  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = augroup,
    callback = function()
      for tab, _ in pairs(vim.deepcopy(sessions)) do
        cleanup_session(tab, false)
      end
      terminal.close_tty()
    end,
  })

  vim.api.nvim_create_autocmd('ColorScheme', {
    group = augroup,
    callback = function()
      if config.get().theme ~= 'nvim' then
        return
      end
      vim.schedule(function()
        for tab, session in pairs(sessions) do
          if
            vim.api.nvim_tabpage_is_valid(tab)
            and vim.api.nvim_win_is_valid(session.preview_win)
          then
            M._restart_bridge(session)
          end
        end
      end)
    end,
  })
end

---@param opts? table
function M.setup(opts)
  config.setup(opts)
  ensure_autocmds()
end

---Open a new tab with Markdown source on the left and mdd preview on the right.
---@param filepath? string
function M.preview(filepath)
  ensure_autocmds()

  local target_file = filepath
  local src_buf = vim.api.nvim_get_current_buf()

  if target_file and target_file ~= '' then
    target_file = vim.fn.fnamemodify(target_file, ':p')
    src_buf = vim.fn.bufadd(target_file)
    vim.fn.bufload(src_buf)
  else
    target_file = vim.api.nvim_buf_get_name(src_buf)
    if target_file == '' then
      notify(
        'Current buffer has no file on disk. Save it first or pass a file path to :MddPreview.',
        vim.log.levels.WARN
      )
      return
    end
    target_file = vim.fn.fnamemodify(target_file, ':p')
  end

  if vim.fn.filereadable(target_file) == 0 then
    notify(
      'File is not readable on disk: ' .. target_file,
      vim.log.levels.ERROR
    )
    return
  end

  -- If a preview tab for this file is already open, jump to it.
  for tab, session in pairs(sessions) do
    if session.file == target_file and vim.api.nvim_tabpage_is_valid(tab) then
      vim.api.nvim_set_current_tabpage(tab)
      return
    end
  end

  local layout = ui.create_preview_tab(src_buf, target_file)
  local session = {
    tab = layout.tab,
    file = target_file,
    src_buf = src_buf,
    src_win = layout.src_win,
    preview_win = layout.preview_win,
    preview_buf = layout.preview_buf,
    sync_scroll = config.get().sync_scroll,
    image_ids = {},
    placements = {},
    last_geom = nil,
    last_sync_ratio = nil,
    status_percent = 0,
    visible = false,
    rm_toggled = false,
    bridge = nil,
    sync_timer = nil,
    resize_timer = nil,
  }

  sessions[layout.tab] = session
  set_render_markdown_toggled(session, true)
  ui.update_winbar(session)

  -- Recompute geometry AFTER winbar is set so content height/row are exact.
  local geom = ui.get_window_geometry(layout.preview_win)
  if not geom then
    cleanup_session(layout.tab, true)
    return
  end
  session.last_geom = geom

  ui.bind_preview_keymaps(layout.preview_buf, {
    send_key = function(data)
      if session.bridge and session.bridge.alive then
        session.bridge:send_key(data)
      end
    end,
    redraw = function()
      M.redraw(layout.tab)
    end,
    toggle_sync = function()
      M.toggle_sync(layout.tab)
    end,
    close_tab = function()
      M.close_tab(layout.tab)
    end,
  })

  session.unbind_src_close = ui.bind_source_close_keymap(src_buf, function()
    return sessions[vim.api.nvim_get_current_tabpage()] ~= nil
  end, function()
    M.close_tab(vim.api.nvim_get_current_tabpage())
  end)

  local ok, err = M._start_bridge(session)
  if not ok then
    cleanup_session(layout.tab, true)
    notify(err or 'Failed to start mdd preview', vim.log.levels.ERROR)
    return
  end
end

---@param session table
---@return boolean ok, string|nil err
function M._start_bridge(session)
  local geom = ui.get_window_geometry(session.preview_win)
  if not geom then
    return false, 'Preview window is no longer valid'
  end
  session.last_geom = geom

  local cell_w, cell_h = terminal.get_cell_size()
  session.cell_w = cell_w
  session.cell_h = cell_h

  local config_dir = nil
  if config.get().theme == 'nvim' then
    config_dir = theme.write_temp_config_dir()
  end

  local tab = session.tab
  local client_ref = nil
  local client, err = bridge.start {
    file = session.file,
    cols = geom.width,
    rows = geom.height,
    cell_w = cell_w,
    cell_h = cell_h,
    bg = terminal.get_osc11_bg(),
    config_dir = config_dir,
    callbacks = {
      on_ready = function(ev)
        if not sessions[tab] or session.bridge ~= client_ref then
          return
        end
        if ev.cell_w and ev.cell_w > 0 then
          session.cell_w = ev.cell_w
        end
        if ev.cell_h and ev.cell_h > 0 then
          session.cell_h = ev.cell_h
        end
      end,
      on_transmit = function(ev)
        if not sessions[tab] or session.bridge ~= client_ref then
          return
        end
        if ev.id and ev.id > 0 then
          session.image_ids[ev.id] = true
        end
        terminal.transmit_chunks(ev.chunks)
      end,
      on_place = function(ev)
        if not sessions[tab] or session.bridge ~= client_ref then
          return
        end
        local key = tostring(ev.id or 0)
          .. ':'
          .. tostring(ev.placement_id or 1)
        session.placements[key] = ev
        if vim.api.nvim_get_current_tabpage() == tab then
          local cur_geom = ui.get_window_geometry(session.preview_win)
          if cur_geom then
            terminal.place_image(
              cur_geom.row + (ev.row_offset or 0),
              cur_geom.col + (ev.col_offset or 0),
              ev.params
            )
            session.visible = true
            session.last_geom = cur_geom
          end
        end
      end,
      on_delete = function(ev)
        if not sessions[tab] or session.bridge ~= client_ref then
          return
        end
        if ev.id and ev.id > 0 then
          if ev.params and ev.params:find('d=I', 1, true) then
            session.image_ids[ev.id] = nil
          end
          local prefix = tostring(ev.id) .. ':'
          for k, _ in pairs(session.placements) do
            if k:sub(1, #prefix) == prefix then
              session.placements[k] = nil
            end
          end
        end
        terminal.send_delete_params(ev.params)
      end,
      on_status = function(ev)
        if not sessions[tab] or session.bridge ~= client_ref then
          return
        end
        if ev.percent ~= nil then
          session.status_percent = ev.percent
          ui.update_winbar(session)
        end
      end,
      on_error = function(msg)
        if session.bridge == client_ref then
          notify(msg, vim.log.levels.WARN)
        end
      end,
      on_exit = function(code)
        if sessions[tab] and session.bridge == client_ref then
          if code ~= 0 then
            notify(
              'mdd exited with code ' .. tostring(code),
              vim.log.levels.WARN
            )
          end
          cleanup_session(tab, false)
        end
      end,
    },
  }

  if not client then
    return false, err
  end

  client_ref = client
  session.bridge = client
  return true, nil
end

---@param session table
function M._restart_bridge(session)
  if session.bridge then
    local old = session.bridge
    session.bridge = nil
    old:stop()
  end
  free_session_graphics(session)
  session.last_sync_ratio = nil
  local ok, err = M._start_bridge(session)
  if not ok then
    notify(err or 'Failed to reload mdd theme', vim.log.levels.WARN)
    return
  end
  if session.sync_scroll then
    sync.schedule_sync(session, 180)
  end
end

---Close the mdd preview window in the specified (or current) tab.
---@param tab? number
function M.close(tab)
  local target_tab = tab or vim.api.nvim_get_current_tabpage()
  if not sessions[target_tab] then
    return
  end
  cleanup_session(target_tab, true)
end

---Close the entire mdd preview tab (cleaning up graphics and mdd process first).
---@param tab? number
function M.close_tab(tab)
  local target_tab = tab or vim.api.nvim_get_current_tabpage()
  local session = sessions[target_tab]
  if not session then
    return
  end

  local tabs = vim.api.nvim_list_tabpages()
  if #tabs > 1 and vim.api.nvim_tabpage_is_valid(target_tab) then
    local tabnr = vim.api.nvim_tabpage_get_number(target_tab)
    cleanup_session(target_tab, false)
    pcall(vim.cmd, tostring(tabnr) .. 'tabclose')
  else
    -- Cannot close the last remaining tab in Neovim; close the preview window instead.
    cleanup_session(target_tab, true)
  end
end

---Toggle mdd preview for the current tab / file.
---@param filepath? string
function M.toggle(filepath)
  local tab = vim.api.nvim_get_current_tabpage()
  if sessions[tab] then
    M.close(tab)
  else
    M.preview(filepath)
  end
end

---Toggle proportional scroll synchronization for the current tab's preview.
---@param tab? number
function M.toggle_sync(tab)
  local target_tab = tab or vim.api.nvim_get_current_tabpage()
  local session = sessions[target_tab]
  if not session then
    notify('No active mdd preview in current tab', vim.log.levels.WARN)
    return
  end
  session.sync_scroll = not session.sync_scroll
  ui.update_winbar(session)
  notify('Scroll sync ' .. (session.sync_scroll and 'enabled' or 'disabled'))
end

---Force redraw / re-placement of the current tab's preview image.
---@param tab? number
function M.redraw(tab)
  local target_tab = tab or vim.api.nvim_get_current_tabpage()
  local session = sessions[target_tab]
  if not session then
    return
  end
  hide_session_graphics(session)
  place_cached(session)
end

---Inspect active preview session state (useful for statuslines / debugging).
---@param tab? number
---@return table|nil
function M.status(tab)
  local target_tab = tab or vim.api.nvim_get_current_tabpage()
  local session = sessions[target_tab]
  if not session then
    return nil
  end
  return {
    active = true,
    file = session.file,
    sync_scroll = session.sync_scroll,
    percent = session.status_percent,
    visible = session.visible,
    cell_w = session.cell_w,
    cell_h = session.cell_h,
  }
end

return M
