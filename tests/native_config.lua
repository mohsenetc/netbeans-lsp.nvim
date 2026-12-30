--- Focused regression checks for native `vim.lsp.config("netbeans", ...)`
--- configuration preserved across plugin setup() calls.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/native_config.lua

io.stdout:setvbuf('no')

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')
local cache_root = vim.fn.stdpath('cache')

-- Earlier native configuration, as from an lsp/netbeans.lua or user config.
local init_calls = 0
local exit_calls = 0
local native_root_calls = 0
local native_root = tmp .. '/native-root'
require('netbeans_lsp.activation').set_trust(native_root, true)
local function native_root_dir(_, on_dir)
  native_root_calls = native_root_calls + 1
  on_dir(native_root)
end
local function native_on_init(client)
  init_calls = init_calls + 1
  client._native_seen = true
end
local function native_on_exit(code, signal, client_id)
  exit_calls = exit_calls + 1
  client_id = client_id
end
local function native_log_handler()
  return 'native-log-handler'
end
local function native_on_attach() end

vim.lsp.config['netbeans'] = {}
vim.lsp.config('netbeans', {
  root_dir = native_root_dir,
  on_init = native_on_init,
  on_exit = native_on_exit,
  on_attach = native_on_attach,
  settings = { nativeSetting = true },
  handlers = { ['window/logMessage'] = native_log_handler },
})

local plugin = require('netbeans_lsp')
local state = require('netbeans_lsp.state')
local launcher = vim.fn.exepath('/bin/sh')
if launcher == '' then
  launcher = '/bin/sh'
end
local sessions = {}
local function fake_client(id)
  local cfg = {}
  local session = state.new_launch(tmp, cfg)
  sessions[#sessions + 1] = session.dir
  return { id = id, config = cfg }
end

plugin.setup({ launcher = launcher })
local cfg = vim.lsp.config['netbeans']
check('native root_dir wrapped when opts.lsp does not supersede', type(cfg.root_dir), 'function')
check('native root_dir preserved in root policy', plugin.config.root_policy.root_dir, native_root_dir)
check('native root_dir returns its configured root', (function()
  local found
  cfg.root_dir(0, function(dir)
    found = dir
  end)
  return found
end)(), native_root)
check('native root callback kept (no extra call)', native_root_calls, 1)
check('native on_init composed into wrapper', type(cfg.on_init), 'function')
check('native on_exit composed into wrapper', type(cfg.on_exit), 'function')
check('native on_attach preserved', cfg.on_attach, native_on_attach)
check('native settings preserved', vim.tbl_get(cfg, 'settings', 'nativeSetting'), true)
check('native handler override preserved', cfg.handlers['window/logMessage'], native_log_handler)
check('plugin handler for other method preserved', type(cfg.handlers['output/write']), 'function')

local client1 = fake_client(7101)
cfg.on_init(client1, {})
check('native on_init called once with plugin lifecycle', init_calls, 1)
check('native on_init received client', client1._native_seen, true)
check('plugin lifecycle attached session', state.for_client(7101) ~= nil, true)
cfg.on_exit(0, 0, 7101)
check('native on_exit called once', exit_calls, 1)
check('plugin lifecycle detached session', state.for_client(7101), nil)

-- Repeated setup with opts.lsp.root_markers supersedes native root_dir but keeps
-- lifecycle hooks and native handler overrides without double-wrapping.
plugin.setup({ launcher = launcher, lsp = { root_markers = { 'custom.marker' } } })
cfg = vim.lsp.config['netbeans']
check('opts.root_markers wraps root_dir for preflight', type(cfg.root_dir), 'function')
check('opts.root_markers sets markers', vim.inspect(cfg.root_markers), vim.inspect({ 'custom.marker' }))
check('opts.root_markers sets root policy mode', plugin.config.root_policy.mode, 'root_markers')
check('native handler survives repeated setup', cfg.handlers['window/logMessage'], native_log_handler)
check('native settings survive repeated setup', vim.tbl_get(cfg, 'settings', 'nativeSetting'), true)
check('native on_attach survives repeated setup', cfg.on_attach, native_on_attach)

local client2 = fake_client(7102)
cfg.on_init(client2, {})
check('native on_init not wrapped twice', init_calls, 2)
cfg.on_exit(0, 0, 7102)
check('native on_exit not wrapped twice', exit_calls, 2)
check('plugin lifecycle still runs after repeated setup', state.for_client(7102), nil)

-- A repeated setup without root overrides restores the native root_dir.
plugin.setup({ launcher = launcher })
cfg = vim.lsp.config['netbeans']
check('native root_dir wrapper restored on default setup', type(cfg.root_dir), 'function')
check('native root_dir policy restored on default setup', plugin.config.root_policy.root_dir, native_root_dir)
check('stale opts.root_markers cleared', cfg.root_markers, nil)

-- opts.lsp.on_init supersedes native on_init while plugin lifecycle still runs.
local opt_init_calls = 0
plugin.setup({
    activation = { trust = false },
  launcher = launcher,
  lsp = {
    on_init = function()
      opt_init_calls = opt_init_calls + 1
    end,
  },
})
cfg = vim.lsp.config['netbeans']
local client3 = fake_client(7103)
cfg.on_init(client3, {})
check('opts.lsp.on_init runs', opt_init_calls, 1)
check('opts.lsp.on_init supersedes native hook', init_calls, 2)
check('plugin lifecycle still attaches with opts hook', state.for_client(7103) ~= nil, true)
cfg.on_exit(0, 0, 7103)
check('native on_exit still selected when opts has no on_exit', exit_calls, 3)

-- checkhealth without a client must report the preserved native root_dir.
local healthcheck = require('netbeans_lsp.healthcheck')
local hlines = {}
local original_health = vim.health
vim.health = {
  start = function() end,
  ok = function(msg)
    hlines[#hlines + 1] = msg
  end,
  info = function(msg)
    hlines[#hlines + 1] = msg
  end,
  warn = function(msg)
    hlines[#hlines + 1] = msg
  end,
  error = function(msg)
    hlines[#hlines + 1] = msg
  end,
}
local health_buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(health_buf, tmp .. '/elsewhere/A.java')
healthcheck.check()
vim.health = original_health
vim.api.nvim_buf_delete(health_buf, { force = true })
local htext = table.concat(hlines, '\n')
check(
  'health reports preserved native root_dir',
  htext:find('project root: ' .. native_root .. ' (from native root_dir)', 1, true) ~= nil,
  true
)

for _, dir in ipairs(sessions) do
  vim.fn.delete(dir, 'rf')
end
state.detach_client(7101)
state.detach_client(7102)
state.detach_client(7103)
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('NATIVE CONFIG PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d native config checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
