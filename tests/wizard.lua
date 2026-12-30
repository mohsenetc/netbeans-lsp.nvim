-- nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/wizard.lua
vim.env.XDG_DATA_HOME = vim.fn.tempname()
local api = vim.api
local config = require('netbeans_lsp.config')
local plugin = require('netbeans_lsp')
local file = config.preferences_path('full')
local function key(lhs)
  return vim.fn.maparg(lhs, 'n', false, true).callback
end
local function press(lhs)
  assert(key(lhs), 'missing ' .. lhs)()
end
local function line()
  return api.nvim_get_current_line()
end
local java = api.nvim_get_current_buf()
vim.bo.filetype = 'java'
local existing = function() end
vim.keymap.set('n', '<F1>', existing)
local calls = {}
local function action(name)
  return function() table.insert(calls, name) end
end
package.loaded.dap = {
  session = function() return true end,
  continue = action('continue'), toggle_breakpoint = action('breakpoint'),
  step_into = existing, step_over = existing, step_out = existing, repl = { open = existing },
  run_last = existing,
}
package.loaded.dapui = { toggle = action('toggle') }
local opts = { launcher = vim.fn.exepath('nvim'), wizard = true, jdk = { scan_system = false } }
plugin.setup(opts)
assert(plugin.config and not plugin.config.setup_error and not key('<F5>'))
local uis = api.nvim_list_uis
api.nvim_list_uis = function() return { {} } end
plugin.setup(opts)
assert(vim.wait(1000, function() return api.nvim_get_current_buf() ~= java end))
api.nvim_list_uis = uis
assert(line():find('Maven'))
press('<Space>')
press('q')
assert(vim.fn.filereadable(file) == 0 and not key('<F5>'))
vim.cmd.NbSetup()
assert(line():find('[x]', 1, true))
press('<Space>')
press('j')
assert(line():find('Gradle'))
press('j')
press('<Space>')
press('k')
press('k')
press('k')
assert(line():find('Debug UI'))
press('<Space>')
press('<CR>')
assert(api.nvim_get_current_buf() == java)
assert(not plugin.config.features.maven and plugin.config.features.gradle)
assert(not plugin.config.options.netbeans.auto_install and plugin.config.options.jdk.auto_install)
assert(plugin.config.options.dap.preset and plugin.config.options.dap.ui)
assert(key('<F1>') == existing)
press('<F9>')
press('<F5>')
press('<leader>du')
assert(vim.deep_equal(calls, { 'breakpoint', 'continue', 'toggle' }))
assert(not opts.dap and not opts.maven)
local spec = require('netbeans_lsp.integrations.lazyvim').spec()
assert(#spec.dependencies == 3 and spec.dependencies[3][1] == 'rcarriga/nvim-dap-ui')
local cfg = config.resolve_setup({ maven = { enabled = true }, dap = { preset = false } })
assert(cfg.features.maven and not cfg.dap.preset)
assert(config.resolve_setup({ wizard = false }).features.maven)
assert(not config.resolve_setup({ profile = 'core' }).features.gradle)
plugin.setup(opts)
assert(key('<F5>') and not plugin.config.features.maven)
vim.keymap.set('n', '<F9>', existing, { buffer = java })
vim.cmd.NbSetup()
press('k')
press('k')
assert(line():find('Preset'))
press('<Space>')
press('<CR>')
assert(not key('<F5>') and key('<F9>') == existing)
assert(not config.resolve({ dap = { preset = 1 } }))
assert(not config.resolve({ wizard = 'false' }))
-- Invalid preferences must leave a usable recovery command.
vim.fn.writefile({ '{' }, file)
plugin.setup(opts)
assert(plugin.config.setup_error:find('Invalid preferences'))
vim.cmd.NbSetup()
press('<CR>')
assert(not plugin.config.setup_error)

-- Exercise independent download gates without network access.
local installer = require('netbeans_lsp.installer')
vim.env.NETBEANS_LSP = nil
installer.find_launcher = function() return nil end
require('netbeans_lsp.jdk').resolve_server = function() return { missing = true, min_major = 21 } end
local downloads = {}
installer.ensure_netbeans_async = function(_, _, done)
  table.insert(downloads, 'nb')
  done({})
end
installer.ensure_server_jdk_async = function(_, _, done)
  table.insert(downloads, 'jdk')
  done({})
end
for _, pair in ipairs({ { false, true }, { true, false }, { true, true }, { false, false } }) do
  plugin.setup({
    profile = 'core', netbeans = { auto_install = pair[1] }, jdk = { auto_install = pair[2] },
  })
end
assert(vim.deep_equal(downloads, { 'jdk', 'nb', 'nb', 'jdk' }))
print('Wizard checks passed')
