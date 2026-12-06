local M = {}

local uv = vim.uv or vim.loop

---Compute normalized scroll ratio [0.0, 1.0] for a source window/buffer.
---@param win number
---@param buf number
---@return number
function M.compute_window_ratio(win, buf)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return 0
  end
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return 0
  end

  local total = vim.api.nvim_buf_line_count(buf)
  if total <= 1 then
    return 0
  end

  local top = vim.fn.line('w0', win)
  local win_height = math.max(1, vim.api.nvim_win_get_height(win))
  local cursor = vim.api.nvim_win_get_cursor(win)
  local cursor_line = cursor and cursor[1] or top

  local cur_ratio =
    math.min(1, math.max(0, (cursor_line - 1) / math.max(1, total - 1)))
  if total <= win_height then
    return cur_ratio
  end

  local max_top = math.max(1, total - win_height)
  local top_ratio = math.min(1, math.max(0, (top - 1) / max_top))
  local ratio = 0.5 * top_ratio + 0.5 * cur_ratio
  if ratio < 0 then
    return 0
  elseif ratio > 1 then
    return 1
  end
  return ratio
end

---Schedule a debounced scroll sync from the source window to the mdd bridge.
---@param session table
---@param debounce_ms number
function M.schedule_sync(session, debounce_ms)
  if
    not session
    or not session.sync_scroll
    or not session.bridge
    or not session.bridge.alive
  then
    return
  end
  if not session.src_win or not vim.api.nvim_win_is_valid(session.src_win) then
    return
  end
  -- Do not fight manual scrolling when user is focused on the preview window.
  if vim.api.nvim_get_current_win() ~= session.src_win then
    return
  end

  if session.sync_timer then
    session.sync_timer:stop()
    session.sync_timer:close()
    session.sync_timer = nil
  end

  local timer = uv.new_timer()
  session.sync_timer = timer
  timer:start(
    math.max(10, debounce_ms or 40),
    0,
    vim.schedule_wrap(function()
      if session.sync_timer == timer then
        timer:stop()
        timer:close()
        session.sync_timer = nil
      end
      if
        not session.sync_scroll
        or not session.bridge
        or not session.bridge.alive
      then
        return
      end
      if not vim.api.nvim_win_is_valid(session.src_win) then
        return
      end
      local src_buf = vim.api.nvim_win_get_buf(session.src_win)
      local ratio = M.compute_window_ratio(session.src_win, src_buf)
      if
        session.last_sync_ratio
        and math.abs(ratio - session.last_sync_ratio) < 0.002
      then
        return
      end
      session.last_sync_ratio = ratio
      session.bridge:scroll_ratio(ratio)
    end)
  )
end

---@param session table
function M.cancel(session)
  if session and session.sync_timer then
    pcall(function()
      session.sync_timer:stop()
      session.sync_timer:close()
    end)
    session.sync_timer = nil
  end
end

return M
