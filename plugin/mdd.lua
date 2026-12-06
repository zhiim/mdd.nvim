if vim.g.loaded_mdd_nvim then
  return
end
vim.g.loaded_mdd_nvim = true

vim.api.nvim_create_user_command('MddPreview', function(opts)
  require('mdd').preview(opts.args ~= '' and opts.args or nil)
end, {
  nargs = '?',
  complete = 'file',
  desc = 'Open Markdown split preview with mdd in a new tab',
})

vim.api.nvim_create_user_command('MddClose', function()
  require('mdd').close()
end, {
  desc = 'Close mdd preview in the current tab',
})

vim.api.nvim_create_user_command('MddToggle', function(opts)
  require('mdd').toggle(opts.args ~= '' and opts.args or nil)
end, {
  nargs = '?',
  complete = 'file',
  desc = 'Toggle mdd Markdown preview',
})

vim.api.nvim_create_user_command('MddSyncToggle', function()
  require('mdd').toggle_sync()
end, {
  desc = 'Toggle proportional scroll sync for mdd preview',
})

vim.api.nvim_create_user_command('MddRedraw', function()
  require('mdd').redraw()
end, {
  desc = 'Redraw mdd preview image in the current tab',
})
