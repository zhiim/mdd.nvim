local M = {}

---Convert 24-bit integer (0xRRGGBB) to "#rrggbb".
---@param rgb number
---@return string
function M.to_hex(rgb)
  return string.format('#%06x', rgb % 0x1000000)
end

---Blend two 24-bit RGB integers by ratio t in [0, 1] (0 = a, 1 = b).
---@param a number
---@param b number
---@param t number
---@return number
function M.blend(a, b, t)
  local ar, ag, ab =
    math.floor(a / 65536) % 256, math.floor(a / 256) % 256, a % 256
  local br, bg, bb =
    math.floor(b / 65536) % 256, math.floor(b / 256) % 256, b % 256
  local r = math.floor(ar + (br - ar) * t + 0.5)
  local g = math.floor(ag + (bg - ag) * t + 0.5)
  local bl = math.floor(ab + (bb - ab) * t + 0.5)
  return r * 65536 + g * 256 + bl
end

---Relative luminance in [0, 1] for dark/light classification.
---@param rgb number
---@return number
function M.luminance(rgb)
  local r = (math.floor(rgb / 65536) % 256) / 255
  local g = (math.floor(rgb / 256) % 256) / 255
  local b = (rgb % 256) / 255
  return 0.2126 * r + 0.7152 * g + 0.0722 * b
end

---Resolve the first available highlight attribute ("fg" or "bg") from a list of groups.
---@param groups string[]
---@param attr "fg"|"bg"
---@return number|nil
local function get_hl_color(groups, attr)
  if not (vim.api and vim.api.nvim_get_hl) then
    return nil
  end
  for _, name in ipairs(groups) do
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
    if ok and type(hl) == 'table' and type(hl[attr]) == 'number' then
      return hl[attr]
    end
  end
  return nil
end

---Build a complete mddog CSS theme string from the current Neovim colorscheme.
---@return string css, "dark"|"light" scheme
function M.generate_css()
  local bg = get_hl_color({ 'Normal' }, 'bg')
  local fg = get_hl_color({ 'Normal' }, 'fg')

  local is_light
  if bg then
    is_light = M.luminance(bg) > 0.5
  else
    is_light = (vim.o and vim.o.background == 'light') or false
  end

  local scheme = is_light and 'light' or 'dark'
  local base = is_light and 'github-light' or 'github-dark'

  bg = bg or (is_light and 0xffffff or 0x1e1e2e)
  fg = fg or (is_light and 0x24292f or 0xcdd6f4)

  local heading = get_hl_color(
    { '@markup.heading.1.markdown', '@markup.heading', 'Title', 'Statement' },
    'fg'
  ) or fg
  local muted = get_hl_color({ 'Comment', 'NonText', 'LineNr' }, 'fg')
    or M.blend(fg, bg, 0.4)
  local link = get_hl_color(
    { '@markup.link.url', '@markup.link', 'Underlined', 'Function', 'Special' },
    'fg'
  ) or (is_light and 0x0969da or 0x58a6ff)

  local surface =
    get_hl_color({ 'NormalFloat', 'CursorLine', 'ColorColumn' }, 'bg')
  if not surface or surface == bg then
    surface = M.blend(bg, fg, is_light and 0.04 or 0.06)
  end

  local alt_bg =
    get_hl_color({ 'StatusLine', 'NormalFloat', 'CursorLine' }, 'bg')
  if not alt_bg or alt_bg == bg then
    alt_bg = M.blend(bg, fg, is_light and 0.05 or 0.07)
  end

  local border =
    get_hl_color({ 'FloatBorder', 'WinSeparator', 'VertSplit', 'LineNr' }, 'fg')
  if not border or border == bg then
    border = M.blend(bg, fg, 0.22)
  end

  local selection_bg = get_hl_color({ 'Visual' }, 'bg')
    or M.blend(bg, link, 0.25)
  local diff_add_bg = get_hl_color({ 'DiffAdd' }, 'bg')
  local diff_del_bg = get_hl_color({ 'DiffDelete' }, 'bg')

  local info = get_hl_color({ 'DiagnosticInfo', 'Function' }, 'fg') or link
  local tip = get_hl_color({ 'DiagnosticOk', 'DiagnosticHint', 'String' }, 'fg')
  local warn =
    get_hl_color({ 'DiagnosticWarn', 'WarningMsg', 'Constant' }, 'fg')
  local err = get_hl_color({ 'DiagnosticError', 'ErrorMsg', 'Error' }, 'fg')
  local important = get_hl_color({ 'Special', 'Keyword', 'Statement' }, 'fg')
    or heading

  -- Syntax highlight tokens for fenced code blocks
  local pl_comment = get_hl_color({ 'Comment' }, 'fg') or muted
  local pl_constant = get_hl_color({ 'Constant', 'Number', 'Boolean' }, 'fg')
  local pl_entity = get_hl_color({ 'Function', 'Type' }, 'fg')
  local pl_keyword =
    get_hl_color({ 'Keyword', 'Statement', 'Conditional' }, 'fg')
  local pl_string = get_hl_color({ 'String' }, 'fg')
  local pl_tag = get_hl_color({ '@tag', 'Tag', 'Type' }, 'fg')
  local pl_variable = get_hl_color({ '@variable', 'Identifier' }, 'fg') or fg
  local pl_inserted = get_hl_color({ 'Added', 'DiffAdd', 'String' }, 'fg')
    or tip
  local pl_deleted = get_hl_color(
    { 'Removed', 'DiffDelete', 'DiagnosticError' },
    'fg'
  ) or err

  local lines = {
    ':root {',
    '  color-scheme: ' .. scheme .. ';',
    '  --mddog-base: ' .. base .. ';',
    '  --mddog-bg: ' .. M.to_hex(bg) .. ';',
    '  --mddog-fg: ' .. M.to_hex(fg) .. ';',
    '  --mddog-text: ' .. M.to_hex(fg) .. ';',
    '  --mddog-fg-bright: ' .. M.to_hex(heading) .. ';',
    '  --mddog-heading: ' .. M.to_hex(heading) .. ';',
    '  --mddog-fg-muted: ' .. M.to_hex(muted) .. ';',
    '  --mddog-text-muted: ' .. M.to_hex(muted) .. ';',
    '  --mddog-alt-bg: ' .. M.to_hex(alt_bg) .. ';',
    '  --mddog-bar-bg: ' .. M.to_hex(alt_bg) .. ';',
    '  --mddog-button-bg: ' .. M.to_hex(alt_bg) .. ';',
    '  --mddog-code-bg: ' .. M.to_hex(surface) .. ';',
    '  --mddog-pre-bg: ' .. M.to_hex(surface) .. ';',
    '  --mddog-border: ' .. M.to_hex(border) .. ';',
    '  --mddog-rule: ' .. M.to_hex(border) .. ';',
    '  --mddog-accent: ' .. M.to_hex(link) .. ';',
    '  --mddog-link: ' .. M.to_hex(link) .. ';',
    '  --mddog-selection-bg: ' .. M.to_hex(selection_bg) .. ';',
    '  --mddog-alert-note: ' .. M.to_hex(info) .. ';',
    '  --mddog-alert-note-bar: ' .. M.to_hex(info) .. ';',
    '  --mddog-alert-important: ' .. M.to_hex(important) .. ';',
    '  --mddog-alert-important-bar: ' .. M.to_hex(important) .. ';',
    '  --mddog-pl-comment: ' .. M.to_hex(pl_comment) .. ';',
    '  --mddog-pl-variable: ' .. M.to_hex(pl_variable) .. ';',
  }

  local function add_opt(token, color)
    if color then
      lines[#lines + 1] = '  ' .. token .. ': ' .. M.to_hex(color) .. ';'
    end
  end

  add_opt('--mddog-diff-add-bg', diff_add_bg)
  add_opt('--mddog-diff-del-bg', diff_del_bg)
  add_opt('--mddog-alert-tip', tip)
  add_opt('--mddog-alert-tip-bar', tip)
  add_opt('--mddog-alert-warning', warn)
  add_opt('--mddog-alert-warning-bar', warn)
  add_opt('--mddog-alert-caution', err)
  add_opt('--mddog-alert-caution-bar', err)
  add_opt('--mddog-pl-constant', pl_constant)
  add_opt('--mddog-pl-entity', pl_entity)
  add_opt('--mddog-pl-keyword', pl_keyword)
  add_opt('--mddog-pl-string', pl_string)
  add_opt('--mddog-pl-tag', pl_tag)
  add_opt('--mddog-pl-inserted', pl_inserted)
  add_opt('--mddog-pl-deleted', pl_deleted)

  lines[#lines + 1] = '}'
  return table.concat(lines, '\n') .. '\n', scheme
end

---Write an isolated temporary XDG config dir for mdd with the generated Neovim CSS theme.
---@return string|nil config_dir
function M.write_temp_config_dir()
  local tmp_root = vim.fn.tempname()
  local mddog_dir = tmp_root .. '/mddog'
  if vim.fn.mkdir(mddog_dir, 'p') ~= 1 then
    return nil
  end

  local css = M.generate_css()
  local css_path = mddog_dir .. '/nvim.css'
  local toml_path = mddog_dir .. '/config.toml'

  local f_css = io.open(css_path, 'wb')
  if not f_css then
    return nil
  end
  f_css:write(css)
  f_css:close()

  local f_toml = io.open(toml_path, 'wb')
  if not f_toml then
    return nil
  end
  f_toml:write 'theme = "nvim.css"\n'
  f_toml:close()

  return tmp_root
end

return M
