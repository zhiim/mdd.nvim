-- Unit tests for mdd.nvim Lua modules (runnable via `luajit tests/test_lua.lua`)

package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local function deepcopy(t)
  if type(t) ~= 'table' then
    return t
  end
  local copy = {}
  for k, v in pairs(t) do
    copy[k] = deepcopy(v)
  end
  return copy
end

local function tbl_deep_extend(_, ...)
  local result = {}
  for i = 1, select('#', ...) do
    local t = select(i, ...)
    if type(t) == 'table' then
      for k, v in pairs(t) do
        if type(v) == 'table' and type(result[k]) == 'table' then
          result[k] = tbl_deep_extend('force', result[k], v)
        else
          result[k] = deepcopy(v)
        end
      end
    end
  end
  return result
end

local sent_raw = {}
local mock_win_pos = { 0, 80 }
local mock_win_w = 80
local mock_win_h = 30
local mock_winbar = ''
local mock_lines = { w0 = 1, ['w$'] = 30, total = 100, cursor = 1 }

_G.vim = {
  deepcopy = deepcopy,
  tbl_deep_extend = tbl_deep_extend,
  env = {},
  o = { background = 'dark', columns = 160 },
  wo = setmetatable({}, {
    __index = function()
      return { winbar = mock_winbar }
    end,
  }),
  api = {
    nvim_ui_send = function(data)
      sent_raw[#sent_raw + 1] = data
    end,
    nvim_get_hl = function()
      return { bg = 0x1e1e2e }
    end,
    nvim_win_is_valid = function()
      return true
    end,
    nvim_buf_is_valid = function()
      return true
    end,
    nvim_win_get_position = function()
      return mock_win_pos
    end,
    nvim_win_get_width = function()
      return mock_win_w
    end,
    nvim_win_get_height = function()
      return mock_win_h
    end,
    nvim_buf_line_count = function()
      return mock_lines.total
    end,
    nvim_win_get_cursor = function()
      return { mock_lines.cursor or mock_lines.w0, 0 }
    end,
  },
  fn = {
    line = function(expr)
      return mock_lines[expr] or 1
    end,
  },
  uv = {},
  schedule = function(fn)
    fn()
  end,
  schedule_wrap = function(fn)
    return fn
  end,
  keymap = {
    _maps = {},
    set = function(mode, lhs, rhs, opts)
      _G.vim.keymap._maps[(opts and opts.buffer or 0) .. ':' .. mode .. ':' .. lhs] =
        { rhs = rhs, opts = opts }
    end,
    del = function(mode, lhs, opts)
      _G.vim.keymap._maps[(opts and opts.buffer or 0) .. ':' .. mode .. ':' .. lhs] =
        nil
    end,
  },
}

local config = require 'mdd.config'
local terminal = require 'mdd.terminal'
local sync = require 'mdd.sync'
local ui = require 'mdd.ui'
local bridge = require 'mdd.bridge'
local theme = require 'mdd.theme'

-- 1. Config defaults & clamping
local cfg = config.setup { split_ratio = 0.45, sync_scroll = false }
assert(cfg.split_ratio == 0.45, 'split_ratio should be 0.45')
assert(cfg.sync_scroll == false, 'sync_scroll should be false')
local cfg2 = config.setup { split_ratio = 0.99 }
assert(cfg2.split_ratio == 0.5, 'out-of-range split_ratio should reset to 0.5')
print '[PASS] config.setup'

-- 2. OSC 11 color conversion
assert(terminal.rgb_to_osc11(0x1e1e2e) == 'rgb:1e1e/1e1e/2e2e')
assert(terminal.get_osc11_bg 'auto' == 'rgb:1e1e/1e1e/2e2e')
assert(terminal.get_osc11_bg 'light' == 'rgb:ffff/ffff/ffff')
assert(terminal.get_osc11_bg 'dark' == 'rgb:1e1e/1e1e/2e2e')
print '[PASS] terminal OSC 11 theme detection'

-- 3. Direct Kitty vs tmux DCS passthrough
vim.env = { KITTY_WINDOW_ID = '1' }
sent_raw = {}
terminal.place_image(
  2,
  81,
  'a=p,i=38001,p=1,x=0,y=0,w=800,h=580,c=80,r=29,C=1,q=2'
)
assert(#sent_raw == 1)
local ESC = '\27'
assert(
  sent_raw[1]:find(ESC .. '7' .. ESC .. '%[2;81H' .. ESC .. '_Ga=p,i=38001')
    ~= nil,
  'Direct Kitty placement sequence mismatch'
)
assert(
  sent_raw[1]:find 'Ptmux;' == nil,
  'Should not wrap in tmux passthrough outside tmux'
)

vim.env = { TMUX = '/tmp/tmux-1000/default,123,0' }
sent_raw = {}
terminal.place_image(2, 81, 'a=p,i=38001,p=1,q=2')
assert(#sent_raw == 1)
local ESC = '\27'
local expected_tmux = ESC
  .. '7'
  .. ESC
  .. '[2;81H'
  .. ESC
  .. 'Ptmux;'
  .. ESC
  .. ESC
  .. '_Ga=p,i=38001,p=1,q=2'
  .. ESC
  .. ESC
  .. '\\'
  .. ESC
  .. '\\'
  .. ESC
  .. '8'
assert(sent_raw[1] == expected_tmux, 'tmux DCS passthrough sequence mismatch')
print '[PASS] terminal Kitty & tmux passthrough formatting'

-- 4. Zellij does NOT wrap in tmux passthrough
vim.env = { ZELLIJ = '0' }
assert(terminal.detect_env().in_zellij == true)
assert(terminal.should_use_tmux_passthrough() == false)
print '[PASS] terminal Zellij detection'

-- 5. Window geometry with and without winbar
mock_win_pos = { 0, 80 }
mock_win_w = 80
mock_win_h = 29
mock_winbar = ''
local g1 = ui.get_window_geometry(1001)
assert(g1.row == 1 and g1.col == 81 and g1.width == 80 and g1.height == 29)

mock_winbar = ' mdd README.md '
local g2 = ui.get_window_geometry(1001)
assert(
  g2.row == 2 and g2.col == 81 and g2.width == 80 and g2.height == 29,
  'winbar must shift content row by +1'
)
print '[PASS] ui.get_window_geometry (with & without winbar)'

-- 6. Proportional scroll ratio computation (including scrolling up from bottom)
mock_win_h = 30
mock_lines = { w0 = 1, ['w$'] = 30, total = 100, cursor = 1 }
assert(sync.compute_window_ratio(1, 1) == 0)
mock_lines = { w0 = 71, ['w$'] = 100, total = 100, cursor = 100 }
assert(sync.compute_window_ratio(1, 1) == 1)
-- Moving cursor up from bottom while last line is still visible must decrease ratio!
mock_lines = { w0 = 71, ['w$'] = 100, total = 100, cursor = 85 }
local r_up = sync.compute_window_ratio(1, 1)
assert(
  r_up < 0.99 and r_up > 0.8,
  'scrolling up from bottom must decrease ratio, got ' .. tostring(r_up)
)
mock_lines = { w0 = 36, ['w$'] = 65, total = 100, cursor = 50 }
local r = sync.compute_window_ratio(1, 1)
assert(math.abs(r - 0.5) < 0.02, 'expected ~0.5, got ' .. tostring(r))
print '[PASS] sync.compute_window_ratio'

-- 7. Bridge script path resolution
local sp = bridge.script_path()
assert(
  sp:match '/python/mdd_bridge%.py$' ~= nil,
  'Unexpected script_path: ' .. tostring(sp)
)
print('[PASS] bridge.script_path -> ' .. sp)

-- 8. Tab-scoped `q` close-tab keymap on source buffer
local in_preview_tab = true
local closed_count = 0
local unbind = ui.bind_source_close_keymap(42, function()
  return in_preview_tab
end, function()
  closed_count = closed_count + 1
end)
local km = vim.keymap._maps['42:n:q']
assert(
  km ~= nil and km.opts.expr == true,
  'Expected expr keymap on source buffer'
)
assert(
  km.rhs() == '' and closed_count == 1,
  'Inside preview tab, q must close tab and return empty string'
)
in_preview_tab = false
assert(
  km.rhs() == 'q' and closed_count == 1,
  'Outside preview tab, q must pass through to Vim'
)
unbind()
assert(
  vim.keymap._maps['42:n:q'] == nil,
  'unbind must remove buffer-local q keymap'
)
print '[PASS] ui.bind_source_close_keymap (tab-scoped q)'

-- 9. Neovim colorscheme -> mddog CSS theme generation
local css, scheme = theme.generate_css()
assert(scheme == 'dark', '0x1e1e2e should classify as dark scheme')
assert(
  css:find('color%-scheme: dark;', 1, false) ~= nil,
  'CSS missing color-scheme'
)
assert(
  css:find('%-%-mddog%-base: github%-dark;', 1, false) ~= nil,
  'CSS missing --mddog-base'
)
assert(
  css:find('%-%-mddog%-bg: #1e1e2e;', 1, false) ~= nil,
  'CSS missing --mddog-bg #1e1e2e'
)
print '[PASS] theme.generate_css (Neovim colorscheme -> mddog CSS)'

print '\nALL LUA UNIT TESTS PASSED!'
