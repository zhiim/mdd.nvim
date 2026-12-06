local config = require 'mdd.config'

local M = {}

---Locate python/mdd_bridge.py relative to this Lua file.
---@return string
function M.script_path()
  local src = debug.getinfo(1, 'S').source
  if src:sub(1, 1) == '@' then
    src = src:sub(2)
  end
  -- .../lua/mdd/bridge.lua -> .../python/mdd_bridge.py
  local root = src:gsub('/lua/mdd/bridge%.lua$', '')
  return root .. '/python/mdd_bridge.py'
end

---@class MddBridgeClient
---@field job_id number
---@field alive boolean
---@field stdout_partial string
---@field callbacks table
local BridgeClient = {}
BridgeClient.__index = BridgeClient

---@param opts { file: string, cols: number, rows: number, bg: string, callbacks: table }
---@return MddBridgeClient|nil, string|nil
function M.start(opts)
  local cfg = config.get()
  local script = M.script_path()

  if vim.fn.executable(cfg.mdd_bin) == 0 then
    return nil,
      string.format(
        'mdd binary not found: %s (install from https://github.com/qu8n/mddog)',
        cfg.mdd_bin
      )
  end
  if vim.fn.executable(cfg.python_bin) == 0 then
    return nil, string.format('python3 binary not found: %s', cfg.python_bin)
  end
  if vim.fn.filereadable(script) == 0 then
    return nil, string.format('mdd_bridge.py not found at: %s', script)
  end

  local cmd = {
    cfg.python_bin,
    '-u',
    script,
    '--file',
    opts.file,
    '--mdd-bin',
    cfg.mdd_bin,
    '--cols',
    tostring(opts.cols),
    '--rows',
    tostring(opts.rows),
    '--cell-w',
    tostring(opts.cell_w or cfg.cell_width or 0),
    '--cell-h',
    tostring(opts.cell_h or cfg.cell_height or 0),
    '--bg',
    opts.bg,
  }

  if opts.config_dir and opts.config_dir ~= '' then
    cmd[#cmd + 1] = '--config-dir'
    cmd[#cmd + 1] = opts.config_dir
  end

  local self = setmetatable({
    job_id = -1,
    alive = false,
    stdout_partial = '',
    callbacks = opts.callbacks or {},
  }, BridgeClient)

  local job_id = vim.fn.jobstart(cmd, {
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = function(_, data)
      if not data then
        return
      end
      self:_on_stdout(data)
    end,
    on_stderr = function(_, data)
      if not data then
        return
      end
      local msg = table.concat(data, '\n'):gsub('^%s+', ''):gsub('%s+$', '')
      if msg ~= '' and self.callbacks.on_error then
        vim.schedule(function()
          self.callbacks.on_error(msg)
        end)
      end
    end,
    on_exit = function(_, code)
      self.alive = false
      if self.callbacks.on_exit then
        vim.schedule(function()
          self.callbacks.on_exit(code)
        end)
      end
    end,
  })

  if job_id <= 0 then
    return nil,
      string.format('Failed to start mdd bridge (jobstart returned %d)', job_id)
  end

  self.job_id = job_id
  self.alive = true
  return self, nil
end

---@param data string[]
function BridgeClient:_on_stdout(data)
  if #data == 0 then
    return
  end
  -- Neovim jobstart on_stdout: first item appends to previous partial line;
  -- last item is a partial line unless empty.
  local lines = {}
  local first = self.stdout_partial .. data[1]
  if #data == 1 then
    self.stdout_partial = first
    return
  end

  lines[1] = first
  for i = 2, #data - 1 do
    lines[#lines + 1] = data[i]
  end
  self.stdout_partial = data[#data]

  for i = 1, #lines do
    local line = lines[i]
    if line ~= '' then
      local ok, ev = pcall(vim.json.decode, line)
      if ok and type(ev) == 'table' then
        vim.schedule(function()
          self:_dispatch(ev)
        end)
      end
    end
  end
end

---@param ev table
function BridgeClient:_dispatch(ev)
  local t = ev.type
  local cb = self.callbacks
  if t == 'ready' and cb.on_ready then
    cb.on_ready(ev)
  elseif t == 'transmit' and cb.on_transmit then
    cb.on_transmit(ev)
  elseif t == 'place' and cb.on_place then
    cb.on_place(ev)
  elseif t == 'delete' and cb.on_delete then
    cb.on_delete(ev)
  elseif t == 'status' and cb.on_status then
    cb.on_status(ev)
  elseif t == 'exit' and cb.on_exit then
    cb.on_exit(ev.code or 0)
  end
end

---@param payload table
function BridgeClient:_send(payload)
  if not self.alive or self.job_id <= 0 then
    return
  end
  local ok, encoded = pcall(vim.json.encode, payload)
  if ok and encoded then
    pcall(vim.fn.chansend, self.job_id, encoded .. '\n')
  end
end

---@param data string
function BridgeClient:send_key(data)
  self:_send { cmd = 'key', data = data }
end

---@param cols number
---@param rows number
---@param cell_w? number
---@param cell_h? number
function BridgeClient:resize(cols, rows, cell_w, cell_h)
  local payload = { cmd = 'resize', cols = cols, rows = rows }
  if cell_w and cell_w > 0 then
    payload.cell_w = cell_w
  end
  if cell_h and cell_h > 0 then
    payload.cell_h = cell_h
  end
  self:_send(payload)
end

---@param ratio number
function BridgeClient:scroll_ratio(ratio)
  self:_send { cmd = 'scroll_ratio', ratio = ratio }
end

function BridgeClient:stop()
  if not self.alive then
    return
  end
  self:_send { cmd = 'quit' }
  self.alive = false
  if self.job_id > 0 then
    pcall(vim.fn.jobstop, self.job_id)
    self.job_id = -1
  end
end

return M
