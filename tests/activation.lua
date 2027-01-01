--- Phase 2.4 checks: activation markers, bounded nested discovery, picker,
--- project trust storage/prompts/commands, and background native LSP start
--- without a Java buffer followed by buffer reuse.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/activation.lua

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

local function read_text(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

local function set_java_filetype(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd('noautocmd setlocal filetype=java')
  end)
end

local function touch_dir(path)
  vim.fn.mkdir(path, 'p')
  return path
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local saved_env = {
  HOME = vim.env.HOME,
  JAVA_HOME = vim.env.JAVA_HOME,
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
}
vim.env.HOME = vim.fs.joinpath(tmp, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.JAVA_HOME = nil
vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')

require('netbeans_lsp.progress').setup({ progress = false })
local notifications = {}
local original_notify = vim.notify
vim.notify = function(msg, level)
  notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end

-- Activation requires the NetBeans LSP config to be enabled (real setup does this).
vim.lsp.config['netbeans'] = {}
vim.lsp.enable('netbeans')

local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local state = require('netbeans_lsp.state')

local function last_notification_contains(text)
  for index = #notifications, 1, -1 do
    if notifications[index].msg:find(text, 1, true) then
      return true
    end
  end
  return false
end

local function test_discovery()
  local cfg = config.resolve({ profile = 'core' })
  local base = vim.fs.joinpath(tmp, 'discovery')

  local marker_cases = {
    ['pom.xml'] = 'maven',
    ['build.gradle'] = 'gradle',
    ['build.gradle.kts'] = 'gradle',
    ['settings.gradle'] = 'gradle',
    ['settings.gradle.kts'] = 'gradle',
  }
  for marker, kind in pairs(marker_cases) do
    local dir = touch_dir(vim.fs.joinpath(base, 'marker-' .. marker))
    write_file(vim.fs.joinpath(dir, marker), { '' })
    local candidates = activation.discover(dir, cfg)
    check('marker activates: ' .. marker, #candidates, 1)
    check('marker kind: ' .. marker, candidates[1] and candidates[1].kind, kind)
    check('marker root: ' .. marker, candidates[1] and candidates[1].root, dir)
  end

  local non_markers = {
    ['.git'] = 'dir',
    ['gradlew'] = 'file',
    ['mvnw'] = 'file',
    ['build.xml'] = 'file',
    ['BUILD.bazel'] = 'file',
    ['MODULE.bazel'] = 'file',
  }
  for name, kind in pairs(non_markers) do
    local dir = touch_dir(vim.fs.joinpath(base, 'non-' .. name:gsub('%.', '_')))
    if kind == 'dir' then
      vim.fn.mkdir(vim.fs.joinpath(dir, name), 'p')
    else
      write_file(vim.fs.joinpath(dir, name), { '' })
    end
    check('non-activation marker ignored: ' .. name, #activation.discover(dir, cfg), 0)
  end

  local gradle_dir = touch_dir(vim.fs.joinpath(base, 'gradle-toggle'))
  write_file(vim.fs.joinpath(gradle_dir, 'build.gradle'), { '' })
  local no_gradle_cfg = config.resolve({ profile = 'core', activation = { gradle_projects = false } })
  check('gradle activation disabled by config', #activation.discover(gradle_dir, no_gradle_cfg), 0)
  local pom_dir = touch_dir(vim.fs.joinpath(base, 'pom-toggle'))
  write_file(vim.fs.joinpath(pom_dir, 'pom.xml'), { '<project></project>' })
  check('maven activation still works with gradle disabled', #activation.discover(pom_dir, no_gradle_cfg), 1)
  local disabled_cfg = config.resolve({ profile = 'core', activation = { enabled = false } })
  check('activation disabled returns no candidates', #activation.discover(pom_dir, disabled_cfg), 0)

  -- Nested project discovery (one level below)
  local sso = touch_dir(vim.fs.joinpath(base, 'sso'))
  touch_dir(vim.fs.joinpath(sso, 'docker'))
  touch_dir(vim.fs.joinpath(sso, 'kubernetes'))
  local app = touch_dir(vim.fs.joinpath(sso, 'app'))
  write_file(vim.fs.joinpath(app, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(app, 'settings.gradle'), { '' })
  local nested = activation.discover(sso, cfg)
  check('nested project discovered', #nested, 1)
  check('nested project root', nested[1] and nested[1].root, app)
  check('nested project kind', nested[1] and nested[1].kind, 'gradle')

  local root_with_child = touch_dir(vim.fs.joinpath(base, 'root-and-child'))
  write_file(vim.fs.joinpath(root_with_child, 'pom.xml'), { '<project></project>' })
  local child = touch_dir(vim.fs.joinpath(root_with_child, 'child'))
  write_file(vim.fs.joinpath(child, 'build.gradle'), { '' })
  local root_only = activation.discover(root_with_child, cfg)
  check('root marker wins over nested child', #root_only, 1)
  check('root marker root is base', root_only[1] and root_only[1].root, root_with_child)

  local multi = touch_dir(vim.fs.joinpath(base, 'multi'))
  local ma = touch_dir(vim.fs.joinpath(multi, 'a'))
  write_file(vim.fs.joinpath(ma, 'pom.xml'), { '<project></project>' })
  local mb = touch_dir(vim.fs.joinpath(multi, 'b'))
  write_file(vim.fs.joinpath(mb, 'build.gradle'), { '' })
  local multiple = activation.discover(multi, cfg)
  check('multiple nested builds discovered', #multiple, 2)
  check('multiple candidates sorted first', multiple[1] and multiple[1].root, ma)
  check('multiple candidates sorted second', multiple[2] and multiple[2].root, mb)

  local deep = touch_dir(vim.fs.joinpath(base, 'deep'))
  local level1 = touch_dir(vim.fs.joinpath(deep, 'level1'))
  local level2 = touch_dir(vim.fs.joinpath(level1, 'level2'))
  write_file(vim.fs.joinpath(level2, 'pom.xml'), { '<project></project>' })
  check('bounded discovery ignores depth 2 by default', #activation.discover(deep, cfg), 0)
  local depth2_cfg = config.resolve({ profile = 'core', activation = { nested_depth = 2 } })
  local deep_found = activation.discover(deep, depth2_cfg)
  check('configured nested depth 2 finds grandchild', #deep_found, 1)
  check('nested depth 2 root', deep_found[1] and deep_found[1].root, level2)

  local ignored = touch_dir(vim.fs.joinpath(base, 'ignored'))
  local hidden = touch_dir(vim.fs.joinpath(ignored, '.hidden'))
  write_file(vim.fs.joinpath(hidden, 'pom.xml'), { '<project></project>' })
  local node_modules = touch_dir(vim.fs.joinpath(ignored, 'node_modules', 'pkg'))
  write_file(vim.fs.joinpath(node_modules, 'pom.xml'), { '<project></project>' })
  local target = touch_dir(vim.fs.joinpath(ignored, 'target'))
  write_file(vim.fs.joinpath(target, 'build.gradle'), { '' })
  check('hidden/ignored directories skipped', #activation.discover(ignored, cfg), 0)
end

local function test_trust()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-trust')
  local root = touch_dir(vim.fs.joinpath(tmp, 'trust-project'))
  check('trust file outside project tree', vim.startswith(activation.trust_path(), vim.env.XDG_DATA_HOME), true)
  check('fresh project has no decision', activation.get_decision(root), nil)
  local ok, err = activation.set_trust(root, true)
  check('set trust true succeeds', ok, true)
  check('set trust true no error', err, nil)
  check('set trust true persisted', activation.get_decision(root), true)
  check('is_trusted true', activation.is_trusted(root), true)
  check('trust file created in data dir', vim.fn.filereadable(activation.trust_path()), 1)
  activation.set_trust(root, false)
  check('set trust false persisted', activation.get_decision(root), false)
  check('is_trusted false', activation.is_trusted(root), false)

  local symlink_root = vim.fs.joinpath(tmp, 'trust-project-link')
  vim.uv.fs_symlink(root, symlink_root)
  activation.set_trust(root, true)
  check('trust decision canonicalizes symlink', activation.get_decision(symlink_root), true)
  os.remove(symlink_root)

  local trust_disabled = { activation = { trust = false } }
  check('trust=false auto trusts', activation.get_decision(root, trust_disabled), true)
  check('trust=false auto trusts untrusted path', activation.get_decision(vim.fs.joinpath(tmp, 'other'), trust_disabled), true)

  -- Corrupt trust file recovers as empty decisions
  write_file(activation.trust_path(), { '{ not json' })
  local loaded, load_err = activation.load_trust()
  check('corrupt trust file loads empty', next(loaded.projects), nil)
  check('corrupt trust file reports error', type(load_err), 'string')
  check('corrupt trust file decision nil', activation.get_decision(root), nil)
  activation.set_trust(root, true)
  check('trust save overwrites corrupt file', activation.get_decision(root), true)

  -- UI prompt paths
  local saved_list_uis = vim.api.nvim_list_uis
  local saved_ui_select = vim.ui.select
  local prompt_calls = {}
  local next_choice = nil
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  vim.ui.select = function(items, opts, on_choice)
    prompt_calls[#prompt_calls + 1] = { items = items, opts = opts }
    on_choice(next_choice ~= nil and next_choice or nil)
  end

  local p1 = touch_dir(vim.fs.joinpath(tmp, 'trust-prompt-accept'))
  next_choice = activation.TRUST_ACCEPT
  local got1
  activation.ensure_trusted(p1, config.resolve({ profile = 'core' }), function(trusted)
    got1 = trusted
  end)
  vim.wait(500, function()
    return got1 ~= nil
  end, 10)
  check('prompt accept callback true', got1, true)
  check('prompt accept persisted', activation.get_decision(p1), true)
  check('prompt accept offered choices', prompt_calls[1] and #prompt_calls[1].items, 2)
  local calls_before = #prompt_calls
  local got1_again
  activation.ensure_trusted(p1, config.resolve({ profile = 'core' }), function(trusted)
    got1_again = trusted
  end)
  vim.wait(500, function()
    return got1_again ~= nil
  end, 10)
  check('remembered trust avoids second prompt', #prompt_calls, calls_before)
  check('remembered trust callback true', got1_again, true)

  local p2 = touch_dir(vim.fs.joinpath(tmp, 'trust-prompt-reject'))
  next_choice = activation.TRUST_REJECT
  local got2
  activation.ensure_trusted(p2, config.resolve({ profile = 'core' }), function(trusted)
    got2 = trusted
  end)
  vim.wait(500, function()
    return got2 ~= nil
  end, 10)
  check('prompt reject callback false', got2, false)
  check('prompt reject persisted', activation.get_decision(p2), false)
  local calls_before_reject = #prompt_calls
  local got2_again
  activation.ensure_trusted(p2, config.resolve({ profile = 'core' }), function(trusted)
    got2_again = trusted
  end)
  vim.wait(500, function()
    return got2_again ~= nil
  end, 10)
  check('remembered reject avoids second prompt', #prompt_calls, calls_before_reject)
  check('remembered reject callback false', got2_again, false)

  local p3 = touch_dir(vim.fs.joinpath(tmp, 'trust-prompt-cancel'))
  next_choice = nil
  local got3
  activation.ensure_trusted(p3, config.resolve({ profile = 'core' }), function(trusted)
    got3 = trusted
  end)
  vim.wait(500, function()
    return got3 ~= nil
  end, 10)
  check('prompt cancel callback false', got3, false)
  check('prompt cancel does not persist decision', activation.get_decision(p3), nil)

  local p4 = touch_dir(vim.fs.joinpath(tmp, 'trust-prompt-join'))
  next_choice = activation.TRUST_ACCEPT
  local join_results = {}
  local pending_choice
  vim.ui.select = function(items, _, on_choice)
    prompt_calls[#prompt_calls + 1] = { items = items }
    pending_choice = function()
      on_choice(next_choice)
    end
  end
  local cfg4 = config.resolve({ profile = 'core' })
  activation.ensure_trusted(p4, cfg4, function(trusted)
    join_results[#join_results + 1] = trusted
  end)
  activation.ensure_trusted(p4, cfg4, function(trusted)
    join_results[#join_results + 1] = trusted
  end)
  check('parallel trust prompt deduplicated', #prompt_calls, calls_before_reject + 2)
  pending_choice()
  vim.wait(500, function()
    return #join_results == 2
  end, 10)
  check('parallel trust waiters both accepted', join_results[1] == true and join_results[2] == true, true)

  -- Headless/no UI refuses automatic trust
  vim.ui.select = saved_ui_select
  vim.api.nvim_list_uis = function()
    return {}
  end
  local p5 = touch_dir(vim.fs.joinpath(tmp, 'trust-headless'))
  notifications = {}
  local got5
  activation.ensure_trusted(p5, config.resolve({ profile = 'core' }), function(trusted)
    got5 = trusted
  end)
  vim.wait(500, function()
    return got5 ~= nil
  end, 10)
  check('headless trust prompt refuses', got5, false)
  check('headless untrusted notification mentions NbTrust', last_notification_contains('NbTrust'), true)
  check('headless untrusted not persisted', activation.get_decision(p5), nil)
  vim.api.nvim_list_uis = saved_list_uis
  vim.ui.select = saved_ui_select

  -- Commands :NbTrust / :NbUntrust
  local commands = require('netbeans_lsp.commands')
  commands.setup({})
  local cmd_project = touch_dir(vim.fs.joinpath(tmp, 'trust-command-project'))
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(cmd_project))
  check('NbTrust command stores true', activation.get_decision(cmd_project), true)
  vim.cmd('NbUntrust ' .. vim.fn.fnameescape(cmd_project))
  check('NbUntrust command stores false', activation.get_decision(cmd_project), false)
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(cmd_project))
  check('NbTrust command after untrust stores true', activation.get_decision(cmd_project), true)

  -- Commands resolve child/module arguments to the converged effective root
  local ws = touch_dir(vim.fs.joinpath(tmp, 'trust-command-workspace'))
  write_file(vim.fs.joinpath(ws, 'settings.gradle'), { "include ':app'" })
  local ws_app = touch_dir(vim.fs.joinpath(ws, 'app'))
  write_file(vim.fs.joinpath(ws_app, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(ws_app, 'src', 'Main.java'), { 'class Main {}' })
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(ws_app))
  check('NbTrust child stores converged parent root', activation.get_decision(ws), true)
  check('NbTrust child does not store child root', activation.get_decision(ws_app), nil)
  vim.cmd('NbUntrust ' .. vim.fn.fnameescape(vim.fs.joinpath(ws_app, 'src', 'Main.java')))
  check('NbUntrust module file revokes converged parent root', activation.get_decision(ws), false)
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(vim.fs.joinpath(ws_app, 'src', 'Main.java')))
  check('NbTrust module file grants converged parent root', activation.get_decision(ws), true)
end

local function test_activation_selection()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-selection')
  local cfg = config.resolve({ profile = 'core', activation = { trust = false } })
  local base = touch_dir(vim.fs.joinpath(tmp, 'selection'))
  local single = touch_dir(vim.fs.joinpath(base, 'single'))
  write_file(vim.fs.joinpath(single, 'pom.xml'), { '<project></project>' })

  local started = {}
  local function starter(root)
    started[#started + 1] = root
    return true
  end
  activation.reset()
  check('single project activate returns true', activation.activate(single, cfg, { start_project = starter }), true)
  check('single project start called', #started, 1)
  check('single project start root', started[1], activation.canonical(single))
  activation.activate(single, cfg, { start_project = starter })
  check('activated project not started twice', #started, 1)

  -- Disabled activation does nothing
  local disabled = config.resolve({ profile = 'core', activation = { enabled = false, trust = false } })
  started = {}
  check('disabled activation returns false', activation.activate(single, disabled, { start_project = starter }), false)
  check('disabled activation no start', #started, 0)

  -- Multiple candidates picker
  local multi = touch_dir(vim.fs.joinpath(base, 'multi'))
  local ma = touch_dir(vim.fs.joinpath(multi, 'a'))
  write_file(vim.fs.joinpath(ma, 'pom.xml'), { '<project></project>' })
  local mb = touch_dir(vim.fs.joinpath(multi, 'b'))
  write_file(vim.fs.joinpath(mb, 'build.gradle'), { '' })
  local saved_ui_select = vim.ui.select
  local picker_seen = {}
  vim.ui.select = function(items, opts, on_choice)
    picker_seen.items = items
    picker_seen.opts = opts
    on_choice(items[2])
  end
  activation.reset()
  started = {}
  activation.activate(multi, cfg, { start_project = starter, ui_available = true })
  vim.wait(500, function()
    return #started == 1
  end, 10)
  check('picker selected project started', #started, 1)
  check('picker selected second candidate', started[1], activation.canonical(mb))
  check('picker items count', #picker_seen.items, 2)
  check(
    'picker label includes relative path and kind',
    picker_seen.opts.format_item(picker_seen.items[1]):find('a %(maven%)') ~= nil,
    true
  )

  -- Picker cancellation starts nothing
  vim.ui.select = function(_, _, on_choice)
    on_choice(nil)
  end
  activation.reset()
  started = {}
  activation.activate(multi, cfg, { start_project = starter, ui_available = true })
  vim.wait(100)
  check('picker cancel starts nothing', #started, 0)

  -- No UI with multiple candidates starts nothing and notifies
  vim.ui.select = saved_ui_select
  activation.reset()
  started = {}
  notifications = {}
  check(
    'multiple projects headless returns false',
    activation.activate(multi, cfg, { start_project = starter, ui_available = false }),
    false
  )
  check('multiple projects headless starts nothing', #started, 0)
  check('multiple projects headless notification', last_notification_contains('multiple Java builds'), true)

  -- Trust gate prevents start; trust prompt accepts; remembered
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-selection-trust')
  local gated = touch_dir(vim.fs.joinpath(base, 'gated'))
  write_file(vim.fs.joinpath(gated, 'pom.xml'), { '<project></project>' })
  local trust_cfg = config.resolve({ profile = 'core' })
  local saved_list_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return {}
  end
  activation.reset()
  started = {}
  notifications = {}
  activation.activate(gated, trust_cfg, { start_project = starter, ui_available = false })
  vim.wait(100)
  check('untrusted headless project not started', #started, 0)
  check('untrusted headless project notified', last_notification_contains('not trusted'), true)
  vim.api.nvim_list_uis = saved_list_uis
  activation.set_trust(gated, true)
  activation.reset()
  activation.activate(gated, trust_cfg, { start_project = starter, ui_available = false })
  check('trusted project starts', #started, 1)
  check('trusted project root', started[1], activation.canonical(gated))

  -- Activation autocmd triggers from cwd on VimEnter
  local auto = touch_dir(vim.fs.joinpath(base, 'auto'))
  write_file(vim.fs.joinpath(auto, 'pom.xml'), { '<project></project>' })
  activation.set_trust(auto, true)
  local original_cwd = vim.uv.cwd()
  vim.cmd('cd ' .. vim.fn.fnameescape(auto))
  activation.reset()
  local auto_started = {}
  activation.setup(config.resolve({ profile = 'core' }), function(root)
    auto_started[#auto_started + 1] = root
    return true
  end)
  vim.api.nvim_exec_autocmds('VimEnter', {})
  local auto_ok = vim.wait(1000, function()
    return #auto_started == 1
  end, 20)
  check('VimEnter activation starts project from cwd', auto_ok, true)
  check('VimEnter activation root', auto_started[1], activation.canonical(auto))
  activation.teardown()
  vim.cmd('cd ' .. vim.fn.fnameescape(original_cwd))
end

local function make_fake_server_script(path, log_path)
  write_file(path, {
    'local log_path = [[' .. log_path .. ']]',
    'local function log(line)',
    "  local fd = io.open(log_path, 'a')",
    '  if fd then fd:write(line .. "\\n"); fd:close() end',
    'end',
    'local function respond(id, result)',
    "  local body = vim.json.encode({ jsonrpc = '2.0', id = id, result = result })",
    '  io.write("Content-Length: " .. #body .. "\\r\\n\\r\\n" .. body)',
    '  io.flush()',
    'end',
    'log("start")',
    'while true do',
    '  local headers = {}',
    '  local eof = false',
    '  while true do',
    "    local line = io.read('*l')",
    '    if not line then eof = true; break end',
    "    line = line:gsub('\\r$', '')",
    "    if line == '' then break end",
    '    local k, v = line:match("^([^:]+):%s*(.*)$")',
    '    if k then headers[k:lower()] = v end',
    '  end',
    '  if eof then break end',
    "  local length = tonumber(headers['content-length'] or '')",
    '  if not length then break end',
    '  local body = io.read(length) or ""',
    '  local ok, msg = pcall(vim.json.decode, body)',
    "  if not ok or type(msg) ~= 'table' then break end",
    '  local method = msg.method',
    '  if method then',
    '    local suffix = ""',
    "    if type(msg.params) == 'table' and type(msg.params.textDocument) == 'table' then",
    "      suffix = ':' .. tostring(msg.params.textDocument.uri)",
    '    end',
    '    log(method .. suffix)',
    "    if method == 'initialize' then",
    '      respond(msg.id, { capabilities = { textDocumentSync = { openClose = true, change = 1 } } })',
    "    elseif method == 'shutdown' then",
    '      respond(msg.id, vim.NIL)',
    "    elseif method == 'exit' then",
    '      break',
    '    elseif msg.id ~= nil then',
    '      respond(msg.id, vim.NIL)',
    '    end',
    '  elseif msg.id ~= nil then',
    '    respond(msg.id, vim.NIL)',
    '  end',
    'end',
  })
end

local function test_background_native_lsp()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-background-lsp')
  local fake_jdk = vim.fs.joinpath(tmp, 'background-jdk21')
  write_file(vim.fs.joinpath(fake_jdk, 'release'), {
    'JAVA_VERSION="21.0.2"',
    'IMPLEMENTOR="Temurin"',
  })
  write_file(vim.fs.joinpath(fake_jdk, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(fake_jdk, 'bin', 'java'), 'rwxr-xr-x')

  local log_path = vim.fs.joinpath(tmp, 'background-lsp.log')
  local server_script = vim.fs.joinpath(tmp, 'fake_lsp_server.lua')
  make_fake_server_script(server_script, log_path)
  local fake_nbcode = vim.fs.joinpath(tmp, 'fake-nbcode-background')
  write_file(fake_nbcode, {
    '#!/bin/sh',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(fake_nbcode, 'rwxr-xr-x')

  local project = touch_dir(vim.fs.joinpath(tmp, 'background-project'))
  write_file(vim.fs.joinpath(project, 'pom.xml'), { '<project></project>' })
  write_file(vim.fs.joinpath(project, 'Main.java'), { 'class Main {}' })
  activation.set_trust(project, true)

  local github_only = touch_dir(vim.fs.joinpath(tmp, 'background-git-only'))
  vim.fn.mkdir(vim.fs.joinpath(github_only, '.git'), 'p')

  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = fake_nbcode,
    jdk_home = fake_jdk,
    progress = false,
    activation = { trust = true },
  })
  vim.wait(100)
  check(
    'unrelated git-only repo has no netbeans client',
    #vim.lsp.get_clients({ name = 'netbeans' }),
    0
  )
  check('git-only activation returns false', activation.activate(github_only, plugin.config.options), false)

  activation.reset()
  notifications = {}
  check('background activation accepted', activation.activate(project, plugin.config.options), true)
  local initialized = vim.wait(5000, function()
    local text = read_text(log_path) or ''
    return text:find('start', 1, true) ~= nil
      and text:find('initialize', 1, true) ~= nil
      and text:find('initialized', 1, true) ~= nil
  end, 20)
  check('background server initializes without Java buffer', initialized, true)
  check('background server has no didOpen before Java buffer', (read_text(log_path) or ''):find('didOpen', 1, true), nil)
  local clients_before = vim.lsp.get_clients({ name = 'netbeans' })
  check('one background netbeans client', #clients_before, 1)
  check('background client root matches project', clients_before[1] and clients_before[1].config.root_dir, activation.canonical(project))
  check('no java buffer exists yet', #vim.tbl_filter(function(buf)
    return vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == 'java'
  end, vim.api.nvim_list_bufs()), 0)
  -- Second activation for same root does not spawn another server
  check('background activation duplicate ignored', activation.activate(project, plugin.config.options), false)
  vim.wait(100)
  check('duplicate activation did not start second server', (read_text(log_path) or ''):find('start', 1, true) ~= nil, true)

  -- Opening a Java buffer attaches to the existing background client
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project, 'Main.java'))
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  local opened = vim.wait(5000, function()
    local text = read_text(log_path) or ''
    return text:find('textDocument/didOpen', 1, true) ~= nil
  end, 20)
  check('Java buffer attaches to background client', opened, true)
  local log_text = read_text(log_path) or ''
  local starts = select(2, log_text:gsub('start\n', ''))
  check('single background server process used', starts, 1)
  check('still one netbeans client after Java open', #vim.lsp.get_clients({ name = 'netbeans' }), 1)
  check('attached client has Java buffer', vim.lsp.buf_is_attached(buf, clients_before[1].id), true)

  for _, client in ipairs(vim.lsp.get_clients({ name = 'netbeans' })) do
    client:stop(1000)
  end
  vim.wait(3000, function()
    return #vim.lsp.get_clients({ name = 'netbeans' }) == 0
  end, 20)
  vim.api.nvim_buf_delete(buf, { force = true })
end

local function test_root_dir_trust_gate()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-root-trust-gate')
  local fake_jdk = vim.fs.joinpath(tmp, 'root-trust-jdk21')
  write_file(vim.fs.joinpath(fake_jdk, 'release'), {
    'JAVA_VERSION="21.0.2"',
    'IMPLEMENTOR="Temurin"',
  })
  write_file(vim.fs.joinpath(fake_jdk, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(fake_jdk, 'bin', 'java'), 'rwxr-xr-x')
  local spawn_marker = vim.fs.joinpath(tmp, 'root-trust-spawned')
  local fake_launcher = vim.fs.joinpath(tmp, 'root-trust-launcher')
  write_file(fake_launcher, {
    '#!/bin/sh',
    'printf spawned >> "' .. spawn_marker .. '"',
    'exit 0',
  })
  vim.fn.setfperm(fake_launcher, 'rwxr-xr-x')
  local project = touch_dir(vim.fs.joinpath(tmp, 'root-trust-project'))
  write_file(vim.fs.joinpath(project, 'pom.xml'), { '<project></project>' })

  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = fake_launcher,
    jdk_home = fake_jdk,
    progress = false,
    activation = { trust = true },
  })
  notifications = {}
  local buf1 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf1, vim.fs.joinpath(project, 'A.java'))
  set_java_filetype(buf1)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf1, modeline = false })
  vim.wait(150)
  check('untrusted Java buffer does not spawn launcher', vim.fn.filereadable(spawn_marker), 0)
  check('untrusted Java buffer notified trust', last_notification_contains('not trusted'), true)
  vim.api.nvim_buf_delete(buf1, { force = true })

  -- Trust prompt through the root_dir wrapper (UI available)
  local saved_list_uis = vim.api.nvim_list_uis
  local saved_ui_select = vim.ui.select
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  local prompted = false
  vim.ui.select = function(items, _, on_choice)
    prompted = true
    on_choice(items[1])
  end
  local buf2 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf2, vim.fs.joinpath(project, 'B.java'))
  set_java_filetype(buf2)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf2, modeline = false })
  local spawned = vim.wait(4000, function()
    return vim.fn.filereadable(spawn_marker) == 1
  end, 20)
  vim.api.nvim_list_uis = saved_list_uis
  vim.ui.select = saved_ui_select
  check('trust prompt offered before import', prompted, true)
  check('trusted prompt allows launcher start', spawned, true)
  check('trust prompt decision stored', activation.get_decision(project), true)
  vim.api.nvim_buf_delete(buf2, { force = true })
end

local function make_fake_jdk21(name)
  local home = vim.fs.joinpath(tmp, name)
  write_file(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="21.0.2"',
    'IMPLEMENTOR="Temurin"',
  })
  write_file(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(home, 'bin', 'java'), 'rwxr-xr-x')
  return home
end

local function make_jdk_tar(name, top, mac_layout, version)
  local src = vim.fs.joinpath(tmp, 'act-jdk-src-' .. name)
  local home
  if mac_layout then
    home = vim.fs.joinpath(src, top, 'Contents', 'Home')
  else
    home = vim.fs.joinpath(src, top)
  end
  write_file(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="' .. version .. '"',
    'IMPLEMENTOR="Temurin"',
  })
  write_file(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(home, 'bin', 'java'), 'rwxr-xr-x')
  local archive = vim.fs.joinpath(tmp, name .. '.tar.gz')
  local res = vim.system({ 'tar', '-czf', archive, '-C', src, top }, { text = true }):wait()
  local checksum = require('netbeans_lsp.download').compute_checksum(archive, 'sha256')
  return archive, checksum, res.code
end

local function test_trust_revocation_and_disable()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-revocation')
  vim.lsp.enable('netbeans')
  local cfg = config.resolve({ profile = 'core', activation = { trust = true } })
  local project = touch_dir(vim.fs.joinpath(tmp, 'revocation-project'))
  write_file(vim.fs.joinpath(project, 'pom.xml'), { '<project></project>' })
  local saved_list_uis = vim.api.nvim_list_uis
  local saved_ui_select = vim.ui.select
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  vim.ui.select = function(items, _, on_choice)
    on_choice(items[1])
  end
  local started = {}
  activation.reset()
  activation.activate(project, cfg, {
    start_project = function(root)
      started[#started + 1] = root
      return true
    end,
    ui_available = true,
  })
  -- Revoke trust and disable NetBeans before scheduled trust continuation runs
  activation.set_trust(project, false)
  vim.lsp.enable('netbeans', false)
  vim.wait(200)
  check('revoked trust prevents background start', #started, 0)
  check('revoked trust persisted false', activation.get_decision(project), false)
  check('disabled LSP stayed disabled', vim.lsp.is_enabled('netbeans'), false)
  vim.api.nvim_list_uis = saved_list_uis
  vim.ui.select = saved_ui_select
  vim.lsp.enable('netbeans')

  -- Foreground prompt path: acceptance followed by revoke+disable before callback
  local data_fg = vim.fs.joinpath(tmp, 'data-revocation-foreground')
  vim.env.XDG_DATA_HOME = data_fg
  local fake_jdk = make_fake_jdk21('revocation-jdk21')
  local spawn_marker = vim.fs.joinpath(tmp, 'revocation-spawned')
  local fake_launcher = vim.fs.joinpath(tmp, 'revocation-launcher')
  write_file(fake_launcher, {
    '#!/bin/sh',
    'printf spawned >> "' .. spawn_marker .. '"',
    'exit 0',
  })
  vim.fn.setfperm(fake_launcher, 'rwxr-xr-x')
  local fg_project = touch_dir(vim.fs.joinpath(tmp, 'revocation-fg-project'))
  write_file(vim.fs.joinpath(fg_project, 'pom.xml'), { '<project></project>' })
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = fake_launcher,
    jdk_home = fake_jdk,
    progress = false,
    activation = { trust = true },
  })
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  vim.ui.select = function(items, _, on_choice)
    on_choice(items[1])
  end
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(fg_project, 'A.java'))
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  activation.set_trust(fg_project, false)
  vim.lsp.enable('netbeans', false)
  vim.wait(200)
  check('foreground revoked prompt does not spawn', vim.fn.filereadable(spawn_marker), 0)
  vim.api.nvim_list_uis = saved_list_uis
  vim.ui.select = saved_ui_select
  vim.lsp.enable('netbeans')
  vim.api.nvim_buf_delete(buf, { force = true })
end

local function test_trust_concurrency()
  local test_file = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))
  local repo_root = vim.fs.dirname(vim.fs.dirname(test_file))
  local data_env = vim.fs.joinpath(tmp, 'data-trust-concurrent')
  vim.env.XDG_DATA_HOME = data_env
  state.ensure_data_dirs()
  local worker = vim.fs.joinpath(tmp, 'trust_worker.lua')
  write_file(worker, {
    "local activation = require('netbeans_lsp.activation')",
    "local ok, err = activation.set_trust(os.getenv('NB_TRUST_PATH'), os.getenv('NB_TRUST_VAL') == '1')",
    'if ok then',
    "  vim.fn.writefile({ 'OK' }, os.getenv('NB_TRUST_RESULT'))",
    "  vim.cmd('qa!')",
    'else',
    "  vim.fn.writefile({ 'ERR:' .. tostring(err) }, os.getenv('NB_TRUST_RESULT'))",
    "  vim.cmd('cq!')",
    'end',
  })
  local function spawn_trust(path, trusted, result)
    local env = vim.fn.environ()
    env.XDG_DATA_HOME = data_env
    env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'trust-cache')
    env.HOME = vim.env.HOME
    env.NB_TRUST_PATH = path
    env.NB_TRUST_VAL = trusted and '1' or '0'
    env.NB_TRUST_RESULT = result
    return vim.system({
      vim.v.progpath,
      '--headless',
      '-u',
      'NONE',
      '--cmd',
      'set rtp^=' .. repo_root,
      '-l',
      worker,
    }, { text = true, env = env })
  end
  for round = 1, 3 do
    local revoke = touch_dir(vim.fs.joinpath(tmp, 'trust-concurrent-revoke-' .. round))
    local grant = touch_dir(vim.fs.joinpath(tmp, 'trust-concurrent-grant-' .. round))
    local keep = touch_dir(vim.fs.joinpath(tmp, 'trust-concurrent-keep-' .. round))
    activation.set_trust(revoke, true)
    activation.set_trust(grant, false)
    activation.set_trust(keep, true)
    local res_a = vim.fs.joinpath(tmp, 'trust-concurrent-res-a-' .. round)
    local res_b = vim.fs.joinpath(tmp, 'trust-concurrent-res-b-' .. round)
    local done = 0
    local procs = {}
    procs[#procs + 1] = spawn_trust(revoke, false, res_a)
    procs[#procs + 1] = spawn_trust(grant, true, res_b)
    for _, proc in ipairs(procs) do
      local res = proc:wait()
      check('concurrent trust worker exit round ' .. round, res.code, 0)
      done = done + 1
    end
    check('concurrent trust both workers ran round ' .. round, done, 2)
    check('concurrent trust revoke kept round ' .. round, activation.get_decision(revoke), false)
    check('concurrent trust grant kept round ' .. round, activation.get_decision(grant), true)
    check('concurrent trust unrelated kept round ' .. round, activation.get_decision(keep), true)
  end
end

local function test_vim_enter_gradle_provisioning()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-vim-enter-gradle')
  local jdk21 = make_fake_jdk21('vim-enter-jdk21')
  local archive, checksum, tar_code = make_jdk_tar('vim-enter-17', 'jdk-17.0.16+8', true, '17.0.16')
  check('VimEnter JDK fixture created', tar_code, 0)
  local paths = state.ensure_data_dirs()
  local cached = vim.fs.joinpath(paths.downloads, 'jdk-vim-enter-17.tar.gz')
  local fd = io.open(cached, 'wb')
  fd:write(io.open(archive, 'rb'):read('*a'))
  fd:close()
  local spec = {
    major = 17,
    url = 'https://example.test/jdk-vim-enter-17.tar.gz',
    filename = 'jdk-vim-enter-17.tar.gz',
    sha256 = checksum,
    version = 'jdk-17.0.16+8',
  }
  local lookup_calls = 0
  local jdk = require('netbeans_lsp.jdk')
  local saved_lookup = jdk.lookup_temurin_async
  jdk.lookup_temurin_async = function(major, _, cb)
    lookup_calls = lookup_calls + 1
    vim.defer_fn(function()
      if major == 17 then
        cb(spec)
      else
        cb(nil, 'unexpected major ' .. tostring(major))
      end
    end, 500)
  end
  local log_path = vim.fs.joinpath(tmp, 'vim-enter-gradle.log')
  local pref_marker = vim.fs.joinpath(tmp, 'vim-enter-gradle-pref')
  local server_script = vim.fs.joinpath(tmp, 'vim_enter_fake_lsp.lua')
  make_fake_server_script(server_script, log_path)
  local fake_launcher = vim.fs.joinpath(tmp, 'vim-enter-nbcode')
  write_file(fake_launcher, {
    '#!/bin/sh',
    'userdir=""',
    'prev=""',
    'for arg in "$@"; do',
    '  if [ "$prev" = "--userdir" ]; then userdir="$arg"; fi',
    '  prev="$arg"',
    'done',
    'if [ -n "$userdir" ]; then',
    '  cp "$userdir/config/Preferences/org/netbeans/modules/gradle.properties" "' .. pref_marker .. '" 2>/dev/null || true',
    'fi',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(fake_launcher, 'rwxr-xr-x')
  local project = touch_dir(vim.fs.joinpath(tmp, 'vim-enter-gradle-project'))
  write_file(vim.fs.joinpath(project, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(project, 'build.gradle'), {
    'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }',
  })
  write_file(vim.fs.joinpath(project, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
  })
  write_file(vim.fs.joinpath(project, 'src', 'Main.java'), { 'class Main {}' })
  activation.set_trust(project, true)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = fake_launcher,
    jdk_home = jdk21,
    progress = false,
    activation = { trust = true },
  })
  local original_cwd = vim.uv.cwd()
  vim.cmd('cd ' .. vim.fn.fnameescape(project))
  activation.reset()
  vim.api.nvim_exec_autocmds('VimEnter', {})
  local started = vim.wait(3000, function()
    return lookup_calls > 0
  end, 20)
  check('VimEnter Gradle provisioning started', started, true)
  check('VimEnter Gradle no client before JDK ready', #vim.lsp.get_clients({ name = 'netbeans' }), 0)
  check('VimEnter Gradle launcher not started yet', vim.fn.filereadable(pref_marker), 0)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project, 'src', 'Main.java'))
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  vim.wait(100)
  check('Java open during provisioning does not spawn early', vim.fn.filereadable(pref_marker), 0)
  local ready = vim.wait(10000, function()
    local pref = read_text(pref_marker) or ''
    local log = read_text(log_path) or ''
    return pref:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil
      and log:find('textDocument/didOpen', 1, true) ~= nil
  end, 25)
  check('VimEnter Gradle background+foreground converge', ready, true)
  local log_text = read_text(log_path) or ''
  local starts = select(2, log_text:gsub('start\n', ''))
  check('VimEnter Gradle single background server', starts, 1)
  check('VimEnter Gradle single netbeans client', #vim.lsp.get_clients({ name = 'netbeans' }), 1)
  check('VimEnter Gradle installed managed JDK 17', state and require('netbeans_lsp.manifest').load().jdks['17'] ~= nil, true)
  local clients = vim.lsp.get_clients({ name = 'netbeans' })
  check('VimEnter Gradle client root canonical', clients[1] and clients[1].config.root_dir, activation.canonical(project))
  for _, client in ipairs(clients) do
    client:stop(1000)
  end
  vim.wait(2000, function()
    return #vim.lsp.get_clients({ name = 'netbeans' }) == 0
  end, 20)
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.cmd('cd ' .. vim.fn.fnameescape(original_cwd))
  jdk.lookup_temurin_async = saved_lookup
end

local function test_workspace_root_convergence()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-workspace-convergence')
  local jdk21 = make_fake_jdk21('workspace-jdk21')
  local workspace = touch_dir(vim.fs.joinpath(tmp, 'workspace-real'))
  write_file(vim.fs.joinpath(workspace, 'settings.gradle'), { "include ':app'" })
  touch_dir(vim.fs.joinpath(workspace, 'app'))
  write_file(vim.fs.joinpath(workspace, 'app', 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(workspace, 'app', 'src', 'Main.java'), { 'class Main {}' })
  local link = vim.fs.joinpath(tmp, 'workspace-link')
  vim.uv.fs_symlink(workspace, link)
  local cfg = config.resolve({ profile = 'core' })
  local from_child = activation.discover(vim.fs.joinpath(workspace, 'app'), cfg)
  check('child build resolves to parent settings root', #from_child, 1)
  check('child build effective root is parent', from_child[1] and from_child[1].root, activation.canonical(workspace))
  local from_link = activation.discover(vim.fs.joinpath(link, 'app'), cfg)
  check('symlinked child resolves to canonical parent', from_link[1] and from_link[1].root, activation.canonical(workspace))
  local parent_candidate = activation.discover(workspace, cfg)
  check('parent dir root candidate matches child effective root', parent_candidate[1] and parent_candidate[1].root, activation.canonical(workspace))

  local log_path = vim.fs.joinpath(tmp, 'workspace-convergence.log')
  local server_script = vim.fs.joinpath(tmp, 'workspace_fake_lsp.lua')
  make_fake_server_script(server_script, log_path)
  local fake_launcher = vim.fs.joinpath(tmp, 'workspace-nbcode')
  write_file(fake_launcher, {
    '#!/bin/sh',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(fake_launcher, 'rwxr-xr-x')
  activation.set_trust(workspace, true)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = fake_launcher,
    jdk_home = jdk21,
    progress = false,
    activation = { trust = true },
  })
  activation.reset()
  check('activate from symlinked child accepted', activation.activate(vim.fs.joinpath(link, 'app'), plugin.config.options), true)
  local initialized = vim.wait(5000, function()
    local text = read_text(log_path) or ''
    return text:find('initialized', 1, true) ~= nil
  end, 20)
  check('background workspace server initialized at parent', initialized, true)
  local clients_before = vim.lsp.get_clients({ name = 'netbeans' })
  check('background workspace one client', #clients_before, 1)
  check('background workspace root canonical parent', clients_before[1] and clients_before[1].config.root_dir, activation.canonical(workspace))
  check('background workspace no didOpen yet', (read_text(log_path) or ''):find('didOpen', 1, true), nil)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(link, 'app', 'src', 'Main.java'))
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  local attached = vim.wait(5000, function()
    return (read_text(log_path) or ''):find('textDocument/didOpen', 1, true) ~= nil
  end, 20)
  check('module file attaches to background parent client', attached, true)
  local log_text = read_text(log_path) or ''
  local starts = select(2, log_text:gsub('start\n', ''))
  check('module file reused single server process', starts, 1)
  local clients_after = vim.lsp.get_clients({ name = 'netbeans' })
  check('module file still one client', #clients_after, 1)
  check('module file client id matches background', clients_after[1] and clients_after[1].id, clients_before[1] and clients_before[1].id)
  check('module buffer attached to background client', clients_after[1] and vim.lsp.buf_is_attached(buf, clients_after[1].id), true)
  for _, client in ipairs(clients_after) do
    client:stop(1000)
  end
  vim.wait(2000, function()
    return #vim.lsp.get_clients({ name = 'netbeans' }) == 0
  end, 20)
  vim.api.nvim_buf_delete(buf, { force = true })
end

local function test_root_policy_dynamic_and_markers()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-policy-dynamic')
  local jdk21 = make_fake_jdk21('policy-dynamic-jdk21')
  local spawn_marker = vim.fs.joinpath(tmp, 'policy-dynamic-spawned')
  local launcher = vim.fs.joinpath(tmp, 'policy-dynamic-launcher')
  write_file(launcher, {
    '#!/bin/sh',
    'printf spawned >> "' .. spawn_marker .. '"',
    'exit 0',
  })
  vim.fn.setfperm(launcher, 'rwxr-xr-x')
  local project = touch_dir(vim.fs.joinpath(tmp, 'policy-dynamic-project'))
  write_file(vim.fs.joinpath(project, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(project, 'build.gradle'), { '' })
  activation.set_trust(project, true)
  local user_cb
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk21,
    progress = false,
    activation = { trust = true },
    lsp = {
      root_dir = function(_, on_dir)
        user_cb = on_dir
      end,
    },
  })
  activation.reset()
  local started = activation.activate(project, plugin.config.options)
  check('dynamic root_dir defers background activation', started, false)
  vim.wait(150)
  check('dynamic root_dir background does not spawn', vim.fn.filereadable(spawn_marker), 0)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project, 'A.java'))
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  vim.wait(100)
  check('dynamic root_dir waits for user callback', type(user_cb), 'function')
  check('dynamic root_dir no spawn before callback', vim.fn.filereadable(spawn_marker), 0)
  user_cb(project)
  local spawned = vim.wait(2000, function()
    return vim.fn.filereadable(spawn_marker) == 1
  end, 20)
  check('dynamic root_dir starts from Java buffer', spawned, true)
  vim.api.nvim_buf_delete(buf, { force = true })

  -- root_markers policy resolves nested discovery to the configured root
  local workspace = touch_dir(vim.fs.joinpath(tmp, 'policy-markers-workspace'))
  write_file(vim.fs.joinpath(workspace, 'settings.gradle'), { '' })
  local child = touch_dir(vim.fs.joinpath(workspace, 'child'))
  write_file(vim.fs.joinpath(child, 'build.gradle'), { '' })
  local cfg = config.resolve({ profile = 'core', activation = { trust = false } })
  activation.setup(cfg, function()
    return true
  end, { mode = 'root_markers', root_markers = { 'settings.gradle' }, source = 'test' })
  activation.reset()
  local candidates = activation.discover(child, cfg)
  check('root_markers policy discovery resolves parent', candidates[1] and candidates[1].root, activation.canonical(workspace))
  activation.teardown()
  activation.setup(cfg, function()
    return true
  end)
end

local function test_workspace_folders_trust()
  local plugin = require('netbeans_lsp')
  local function spawn_launcher(path, marker)
    write_file(path, {
      '#!/bin/sh',
      'printf spawned >> "' .. marker .. '"',
      'exit 0',
    })
    vim.fn.setfperm(path, 'rwxr-xr-x')
  end

  -- Background path rejects a denied alternate workspace folder
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-workspace-folders-bg')
  local jdk21 = make_fake_jdk21('wf-bg-jdk21')
  local root_proj = touch_dir(vim.fs.joinpath(tmp, 'wf-root-project'))
  write_file(vim.fs.joinpath(root_proj, 'pom.xml'), { '<project></project>' })
  local denied = touch_dir(vim.fs.joinpath(tmp, 'wf-denied-project'))
  write_file(vim.fs.joinpath(denied, 'pom.xml'), { '<project></project>' })
  activation.set_trust(root_proj, true)
  activation.set_trust(denied, false)
  local spawn_marker = vim.fs.joinpath(tmp, 'wf-bg-spawned')
  local launcher = vim.fs.joinpath(tmp, 'wf-bg-launcher')
  spawn_launcher(launcher, spawn_marker)
  local folders = {
    { uri = vim.uri_from_fname(root_proj), name = 'root' },
    { uri = vim.uri_from_fname(denied), name = 'denied' },
  }
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk21,
    progress = false,
    activation = { trust = true },
    lsp = { workspace_folders = folders },
  })
  activation.reset()
  notifications = {}
  activation.activate(root_proj, plugin.config.options)
  vim.wait(200)
  check('background denied workspace folder prevents launch', vim.fn.filereadable(spawn_marker), 0)
  check('background denied workspace folder notified', last_notification_contains('not trusted'), true)

  -- Background path preserves a valid explicit workspace_folders list
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-workspace-folders-valid')
  local jdk_valid = make_fake_jdk21('wf-valid-jdk21')
  local extra = touch_dir(vim.fs.joinpath(tmp, 'wf-extra-trusted'))
  write_file(vim.fs.joinpath(extra, 'pom.xml'), { '<project></project>' })
  activation.set_trust(root_proj, true)
  activation.set_trust(extra, true)
  local log_path = vim.fs.joinpath(tmp, 'wf-valid.log')
  local server_script = vim.fs.joinpath(tmp, 'wf_valid_fake_lsp.lua')
  make_fake_server_script(server_script, log_path)
  local valid_launcher = vim.fs.joinpath(tmp, 'wf-valid-launcher')
  write_file(valid_launcher, {
    '#!/bin/sh',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(valid_launcher, 'rwxr-xr-x')
  local valid_folders = {
    { uri = vim.uri_from_fname(root_proj), name = 'root' },
    { uri = vim.uri_from_fname(extra), name = 'extra' },
  }
  plugin.setup({
    profile = 'core',
    launcher = valid_launcher,
    jdk_home = jdk_valid,
    progress = false,
    activation = { trust = true },
    lsp = { workspace_folders = valid_folders },
  })
  activation.reset()
  activation.activate(root_proj, plugin.config.options)
  local valid_started = vim.wait(5000, function()
    return (read_text(log_path) or ''):find('initialized', 1, true) ~= nil
  end, 20)
  check('valid explicit workspace folders start', valid_started, true)
  local client = vim.lsp.get_clients({ name = 'netbeans' })[1]
  check('valid explicit workspace folders preserved count', client and #client.config.workspace_folders, 2)
  check(
    'valid explicit workspace folders preserve URIs',
    client and client.config.workspace_folders[1].uri == valid_folders[1].uri and client.config.workspace_folders[2].uri == valid_folders[2].uri,
    true
  )
  if client then
    client:stop(1000)
    vim.wait(2000, function()
      return #vim.lsp.get_clients({ name = 'netbeans' }) == 0
    end, 20)
  end

  -- Foreground path rejects denied alternate workspace folder, then allows when trusted
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-workspace-folders-fg')
  local jdk_fg = make_fake_jdk21('wf-fg-jdk21')
  local fg_marker = vim.fs.joinpath(tmp, 'wf-fg-spawned')
  local fg_launcher = vim.fs.joinpath(tmp, 'wf-fg-launcher')
  spawn_launcher(fg_launcher, fg_marker)
  activation.set_trust(root_proj, true)
  activation.set_trust(denied, false)
  plugin.setup({
    profile = 'core',
    launcher = fg_launcher,
    jdk_home = jdk_fg,
    progress = false,
    activation = { trust = true },
    lsp = { workspace_folders = folders },
  })
  local buf1 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf1, vim.fs.joinpath(root_proj, 'A.java'))
  set_java_filetype(buf1)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf1, modeline = false })
  vim.wait(200)
  check('foreground denied workspace folder prevents launch', vim.fn.filereadable(fg_marker), 0)
  vim.api.nvim_buf_delete(buf1, { force = true })
  activation.set_trust(denied, true)
  local buf2 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf2, vim.fs.joinpath(root_proj, 'B.java'))
  set_java_filetype(buf2)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf2, modeline = false })
  local fg_started = vim.wait(2000, function()
    return vim.fn.filereadable(fg_marker) == 1
  end, 20)
  check('foreground allowed workspace folders start', fg_started, true)
  vim.api.nvim_buf_delete(buf2, { force = true })
end

local function test_nil_root_and_mutable_workspace_trust()
  local plugin = require('netbeans_lsp')
  local function spawn_launcher(path, marker)
    write_file(path, {
      '#!/bin/sh',
      'printf spawned >> "' .. marker .. '"',
      'exit 0',
    })
    vim.fn.setfperm(path, 'rwxr-xr-x')
  end

  -- Nil root resolver with explicit denied workspace folder must not start
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-nil-root-denied')
  local jdk21 = make_fake_jdk21('nil-root-jdk21')
  local denied = touch_dir(vim.fs.joinpath(tmp, 'nil-root-denied'))
  write_file(vim.fs.joinpath(denied, 'pom.xml'), { '<project></project>' })
  activation.set_trust(denied, false)
  local spawn_marker = vim.fs.joinpath(tmp, 'nil-root-denied-spawned')
  local launcher = vim.fs.joinpath(tmp, 'nil-root-denied-launcher')
  spawn_launcher(launcher, spawn_marker)
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk21,
    progress = false,
    activation = { trust = true },
    lsp = {
      root_dir = function(_, cb)
        cb(nil)
      end,
      workspace_folders = { { uri = vim.uri_from_fname(denied), name = 'denied' } },
    },
  })
  local plain = touch_dir(vim.fs.joinpath(tmp, 'nil-root-plain'))
  local buf1 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf1, vim.fs.joinpath(plain, 'A.java'))
  set_java_filetype(buf1)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf1, modeline = false })
  vim.wait(200)
  check('nil root denied workspace prevents launch', vim.fn.filereadable(spawn_marker), 0)
  vim.api.nvim_buf_delete(buf1, { force = true })

  -- Nil root resolver with explicit trusted workspace folder starts and preserves list
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-nil-root-trusted')
  local jdk21_ok = make_fake_jdk21('nil-root-trusted-jdk21')
  local trusted_ws = touch_dir(vim.fs.joinpath(tmp, 'nil-root-trusted-ws'))
  write_file(vim.fs.joinpath(trusted_ws, 'pom.xml'), { '<project></project>' })
  activation.set_trust(trusted_ws, true)
  local log_path = vim.fs.joinpath(tmp, 'nil-root-trusted.log')
  local server_script = vim.fs.joinpath(tmp, 'nil_root_fake_lsp.lua')
  make_fake_server_script(server_script, log_path)
  local server_launcher = vim.fs.joinpath(tmp, 'nil-root-trusted-launcher')
  write_file(server_launcher, {
    '#!/bin/sh',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(server_launcher, 'rwxr-xr-x')
  local folders = { { uri = vim.uri_from_fname(trusted_ws), name = 'trusted' } }
  plugin.setup({
    profile = 'core',
    launcher = server_launcher,
    jdk_home = jdk21_ok,
    progress = false,
    activation = { trust = true },
    lsp = {
      root_dir = function(_, cb)
        cb(nil)
      end,
      workspace_folders = folders,
    },
  })
  local buf2 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf2, vim.fs.joinpath(plain, 'B.java'))
  set_java_filetype(buf2)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf2, modeline = false })
  local nil_trusted_started = vim.wait(5000, function()
    return (read_text(log_path) or ''):find('initialized', 1, true) ~= nil
  end, 20)
  check('nil root trusted workspace starts', nil_trusted_started, true)
  local nil_client = vim.lsp.get_clients({ name = 'netbeans' })[1]
  check(
    'nil root trusted workspace folders preserved',
    nil_client and #nil_client.config.workspace_folders == 1 and nil_client.config.workspace_folders[1].uri == folders[1].uri,
    true
  )
  if nil_client then
    nil_client:stop(1000)
    vim.wait(2000, function()
      return #vim.lsp.get_clients({ name = 'netbeans' }) == 0
    end, 20)
  end
  vim.api.nvim_buf_delete(buf2, { force = true })

  -- Workspace folders mutated through native config after setup are rechecked
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-mutable-native-workspace')
  local jdk_mut = make_fake_jdk21('mutable-jdk21')
  local root_proj = touch_dir(vim.fs.joinpath(tmp, 'mutable-root-project'))
  write_file(vim.fs.joinpath(root_proj, 'pom.xml'), { '<project></project>' })
  local denied_ws = touch_dir(vim.fs.joinpath(tmp, 'mutable-denied-ws'))
  write_file(vim.fs.joinpath(denied_ws, 'pom.xml'), { '<project></project>' })
  activation.set_trust(root_proj, true)
  activation.set_trust(denied_ws, false)
  local mutable_marker = vim.fs.joinpath(tmp, 'mutable-spawned')
  local mutable_launcher = vim.fs.joinpath(tmp, 'mutable-launcher')
  spawn_launcher(mutable_launcher, mutable_marker)
  plugin.setup({
    profile = 'core',
    launcher = mutable_launcher,
    jdk_home = jdk_mut,
    progress = false,
    activation = { trust = true },
    lsp = {
      workspace_folders = { { uri = vim.uri_from_fname(root_proj), name = 'root' } },
    },
  })
  vim.lsp.config('netbeans', {
    workspace_folders = {
      { uri = vim.uri_from_fname(root_proj), name = 'root' },
      { uri = vim.uri_from_fname(denied_ws), name = 'denied' },
    },
  })
  local buf3 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf3, vim.fs.joinpath(root_proj, 'C.java'))
  set_java_filetype(buf3)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf3, modeline = false })
  vim.wait(200)
  check('native-mutated denied workspace blocks foreground launch', vim.fn.filereadable(mutable_marker), 0)
  activation.reset()
  activation.activate(root_proj, plugin.config.options)
  vim.wait(200)
  check('native-mutated denied workspace blocks background launch', vim.fn.filereadable(mutable_marker), 0)
  local cmd_ok, cmd_result = pcall(vim.lsp.config['netbeans'].cmd, {}, {
    root_dir = root_proj,
    workspace_folders = {
      { uri = vim.uri_from_fname(root_proj), name = 'root' },
      { uri = vim.uri_from_fname(denied_ws), name = 'denied' },
    },
  })
  if vim.fn.has('nvim-0.13') == 1 then
    check('cmd creation trust gate rejects denied workspace', cmd_ok and cmd_result, nil)
  else
    check('cmd creation trust gate rejects denied workspace', cmd_ok, false)
    check(
      'cmd creation trust gate denial message',
      tostring(cmd_result):find('refusing to start untrusted project/workspace', 1, true) ~= nil,
      true
    )
  end
  -- Restore the mutable native config so later setup snapshots stay isolated
  vim.lsp.config('netbeans', {
    workspace_folders = { { uri = vim.uri_from_fname(root_proj), name = 'root' } },
  })
  vim.api.nvim_buf_delete(buf3, { force = true })
end

local function test_trust_commands_fixed_root()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-trust-fixed-root')
  local jdk21 = make_fake_jdk21('fixed-trust-jdk21')
  local primary = touch_dir(vim.fs.joinpath(tmp, 'fixed-trust-primary'))
  write_file(vim.fs.joinpath(primary, 'pom.xml'), { '<project></project>' })
  write_file(vim.fs.joinpath(primary, 'src', 'A.java'), { 'class A {}' })
  local alternate = touch_dir(vim.fs.joinpath(tmp, 'fixed-trust-alternate'))
  write_file(vim.fs.joinpath(alternate, 'pom.xml'), { '<project></project>' })
  write_file(vim.fs.joinpath(alternate, 'src', 'B.java'), { 'class B {}' })
  local independent = touch_dir(vim.fs.joinpath(tmp, 'fixed-trust-independent'))
  write_file(vim.fs.joinpath(independent, 'pom.xml'), { '<project></project>' })
  activation.set_trust(primary, true)
  activation.set_trust(alternate, true)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = '/bin/sh',
    jdk_home = jdk21,
    progress = false,
    activation = { trust = true },
    lsp = {
      root_dir = primary,
      workspace_folders = {
        { uri = vim.uri_from_fname(primary), name = 'primary' },
        { uri = vim.uri_from_fname(alternate), name = 'alternate' },
      },
    },
  })
  check('fixed root policy active', plugin.config.root_policy.root_dir, primary)
  vim.cmd('NbUntrust ' .. vim.fn.fnameescape(alternate))
  check('explicit workspace revoke targets alternate', activation.get_decision(alternate), false)
  check('explicit workspace revoke leaves primary trusted', activation.get_decision(primary), true)
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(vim.fs.joinpath(alternate, 'src', 'B.java')))
  check('explicit module grant targets alternate', activation.get_decision(alternate), true)
  check('explicit module grant leaves primary trusted', activation.get_decision(primary), true)
  activation.set_trust(primary, false)
  activation.set_trust(alternate, false)
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(independent))
  check('explicit independent path granted itself', activation.get_decision(independent), true)
  check('explicit independent grant does not touch primary', activation.get_decision(primary), false)
  check('explicit independent grant does not touch alternate', activation.get_decision(alternate), false)
  -- No-argument current-root selection still follows the configured root policy
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(primary, 'src', 'A.java'))
  vim.api.nvim_set_current_buf(buf)
  vim.cmd('NbUntrust')
  check('no-arg untrust targets current configured root', activation.get_decision(primary), false)
  check('no-arg untrust leaves alternate unchanged', activation.get_decision(alternate), false)
  activation.set_trust(primary, true)
  activation.set_trust(alternate, true)
  vim.cmd('NbUntrust')
  check('no-arg untrust revokes primary', activation.get_decision(primary), false)
  check('no-arg untrust does not revoke alternate', activation.get_decision(alternate), true)
  vim.api.nvim_buf_delete(buf, { force = true })
end

local function test_trust_commands_nested_workspaces()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-trust-nested-workspaces')
  local jdk21 = make_fake_jdk21('nested-trust-jdk21')
  local parent = touch_dir(vim.fs.joinpath(tmp, 'nested-trust-parent'))
  write_file(vim.fs.joinpath(parent, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(parent, 'src', 'Parent.java'), { 'class Parent {}' })
  local nested = touch_dir(vim.fs.joinpath(parent, 'nested'))
  write_file(vim.fs.joinpath(nested, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(nested, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(nested, 'src', 'Nested.java'), { 'class Nested {}' })
  write_file(vim.fs.joinpath(nested, 'src', 'Second.java'), { 'class Second {}' })
  local plugin = require('netbeans_lsp')
  local function setup_folders(folders)
    plugin.setup({
      profile = 'core',
      launcher = '/bin/sh',
      jdk_home = jdk21,
      progress = false,
      activation = { trust = true },
      lsp = {
        root_dir = parent,
        workspace_folders = folders,
      },
    })
  end
  activation.set_trust(parent, true)
  activation.set_trust(nested, true)
  setup_folders({
    { uri = vim.uri_from_fname(parent), name = 'parent' },
    { uri = vim.uri_from_fname(nested), name = 'nested' },
  })
  vim.cmd('NbUntrust ' .. vim.fn.fnameescape(nested))
  check('nested workspace revoke targets nested', activation.get_decision(nested), false)
  check('nested workspace revoke leaves parent trusted', activation.get_decision(parent), true)
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(vim.fs.joinpath(nested, 'src', 'Nested.java')))
  check('nested workspace descendant grant targets nested', activation.get_decision(nested), true)
  check('nested workspace descendant grant leaves parent trusted', activation.get_decision(parent), true)
  vim.cmd('NbUntrust ' .. vim.fn.fnameescape(vim.fs.joinpath(nested, 'src', 'Second.java')))
  check('nested workspace descendant revoke targets nested', activation.get_decision(nested), false)
  check('nested workspace descendant revoke leaves parent trusted', activation.get_decision(parent), true)

  activation.set_trust(parent, true)
  activation.set_trust(nested, true)
  setup_folders({
    { uri = vim.uri_from_fname(nested), name = 'nested' },
    { uri = vim.uri_from_fname(parent), name = 'parent' },
  })
  vim.cmd('NbUntrust ' .. vim.fn.fnameescape(vim.fs.joinpath(nested, 'src', 'Nested.java')))
  check('reverse nested workspace descendant revoke targets nested', activation.get_decision(nested), false)
  check('reverse nested workspace descendant revoke leaves parent trusted', activation.get_decision(parent), true)
  vim.cmd('NbTrust ' .. vim.fn.fnameescape(nested))
  check('reverse nested workspace folder grant targets nested', activation.get_decision(nested), true)
  check('reverse nested workspace folder grant leaves parent trusted', activation.get_decision(parent), true)
  vim.cmd('NbUntrust ' .. vim.fn.fnameescape(vim.fs.joinpath(parent, 'src', 'Parent.java')))
  check('reverse parent descendant revoke targets parent', activation.get_decision(parent), false)
  check('reverse parent descendant revoke leaves nested trusted', activation.get_decision(nested), true)
end

local function test_denied_file_owner_trust()
  local plugin = require('netbeans_lsp')
  local function make_server(name)
    local log_path = vim.fs.joinpath(tmp, name .. '.log')
    local server_script = vim.fs.joinpath(tmp, name .. '_fake_lsp.lua')
    make_fake_server_script(server_script, log_path)
    local launcher = vim.fs.joinpath(tmp, name .. '-launcher')
    write_file(launcher, {
      '#!/bin/sh',
      'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
    })
    vim.fn.setfperm(launcher, 'rwxr-xr-x')
    return launcher, log_path
  end
  local function make_fixture(name)
    local parent = touch_dir(vim.fs.joinpath(tmp, name .. '-parent'))
    write_file(vim.fs.joinpath(parent, 'settings.gradle'), { '' })
    write_file(vim.fs.joinpath(parent, 'src', 'Parent.java'), { 'class Parent {}' })
    write_file(vim.fs.joinpath(parent, 'src', 'Parent2.java'), { 'class Parent2 {}' })
    local nested = touch_dir(vim.fs.joinpath(parent, 'nested'))
    write_file(vim.fs.joinpath(nested, 'settings.gradle'), { '' })
    write_file(vim.fs.joinpath(nested, 'build.gradle'), { '' })
    write_file(vim.fs.joinpath(nested, 'src', 'Nested.java'), { 'class Nested {}' })
    write_file(vim.fs.joinpath(nested, 'src', 'Nested2.java'), { 'class Nested2 {}' })
    write_file(vim.fs.joinpath(nested, 'src', 'Nested3.java'), { 'class Nested3 {}' })
    activation.set_trust(parent, true)
    activation.set_trust(nested, false)
    return parent, nested
  end
  local function open_java(path)
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, path)
    set_java_filetype(buf)
    vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
    return buf
  end
  local function stop_clients()
    for _, client in ipairs(vim.lsp.get_clients({ name = 'netbeans' })) do
      client:stop(1000)
    end
    vim.wait(2000, function()
      return #vim.lsp.get_clients({ name = 'netbeans' }) == 0
    end, 20)
  end
  local function count_occurrences(text, needle)
    local count = 0
    local start = 1
    while true do
      local found = text:find(needle, start, true)
      if not found then
        return count
      end
      count = count + 1
      start = found + #needle
    end
  end

  -- Nil root callback: standalone buffers work, denied nested owner is blocked
  -- even when a client is already running and could be reused.
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-denied-owner-nil')
  local jdk_nil = make_fake_jdk21('denied-owner-nil-jdk21')
  local standalone = touch_dir(vim.fs.joinpath(tmp, 'denied-owner-standalone'))
  write_file(vim.fs.joinpath(standalone, 'Plain.java'), { 'class Plain {}' })
  local parent_nil, nested_nil = make_fixture('denied-owner-nil')
  local nil_launcher, nil_log = make_server('denied-owner-nil')
  plugin.setup({
    profile = 'core',
    launcher = nil_launcher,
    jdk_home = jdk_nil,
    progress = false,
    activation = { trust = true },
    lsp = {
      root_dir = function(_, cb)
        cb(nil)
      end,
    },
  })
  local standalone_buf = open_java(vim.fs.joinpath(standalone, 'Plain.java'))
  local standalone_ready = vim.wait(5000, function()
    local text = read_text(nil_log) or ''
    return text:find('initialized', 1, true) ~= nil and text:find('textDocument/didOpen', 1, true) ~= nil
  end, 20)
  check('standalone Java buffer still starts with nil root', standalone_ready, true)
  local nil_clients = vim.lsp.get_clients({ name = 'netbeans' })
  check('standalone Java buffer has one client', #nil_clients, 1)
  check(
    'standalone Java buffer attached',
    nil_clients[1] and vim.lsp.buf_is_attached(standalone_buf, nil_clients[1].id),
    true
  )
  local nested_buf = open_java(vim.fs.joinpath(nested_nil, 'src', 'Nested.java'))
  vim.wait(250)
  local nil_log_text = read_text(nil_log) or ''
  check('nil root denied nested owner did not didOpen', count_occurrences(nil_log_text, 'textDocument/didOpen'), 1)
  check('nil root denied nested owner did not attach', nil_clients[1] and vim.lsp.buf_is_attached(nested_buf, nil_clients[1].id), false)
  check('nil root denied nested owner single client', #vim.lsp.get_clients({ name = 'netbeans' }), 1)
  check('nil root denied nested owner single server', count_occurrences(nil_log_text, '\nstart\n') + (nil_log_text:sub(1, 6) == 'start\n' and 1 or 0), 1)
  vim.api.nvim_buf_delete(nested_buf, { force = true })
  vim.api.nvim_buf_delete(standalone_buf, { force = true })
  stop_clients()

  -- Fixed trusted parent root: background client exists and is reused for a
  -- trusted parent file, but denied nested owner files never attach.
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-denied-owner-fixed')
  local jdk_fixed = make_fake_jdk21('denied-owner-fixed-jdk21')
  local parent_fixed, nested_fixed = make_fixture('denied-owner-fixed')
  local fixed_launcher, fixed_log = make_server('denied-owner-fixed')
  plugin.setup({
    profile = 'core',
    launcher = fixed_launcher,
    jdk_home = jdk_fixed,
    progress = false,
    activation = { trust = true },
    lsp = {
      root_dir = parent_fixed,
    },
  })
  activation.reset()
  check('fixed parent background activation accepted', activation.activate(parent_fixed, plugin.config.options), true)
  local fixed_initialized = vim.wait(5000, function()
    local text = read_text(fixed_log) or ''
    return text:find('initialized', 1, true) ~= nil
  end, 20)
  check('fixed parent background client initialized', fixed_initialized, true)
  local fixed_clients = vim.lsp.get_clients({ name = 'netbeans' })
  local fixed_client_id = fixed_clients[1] and fixed_clients[1].id
  check('fixed parent one background client', #fixed_clients, 1)
  local fixed_nested_buf = open_java(vim.fs.joinpath(nested_fixed, 'src', 'Nested.java'))
  vim.wait(250)
  local fixed_log_text = read_text(fixed_log) or ''
  check('fixed root denied nested owner no didOpen', count_occurrences(fixed_log_text, 'textDocument/didOpen'), 0)
  check(
    'fixed root denied nested owner not attached to running client',
    fixed_client_id and vim.lsp.buf_is_attached(fixed_nested_buf, fixed_client_id),
    false
  )
  check('fixed root denied nested owner single client', #vim.lsp.get_clients({ name = 'netbeans' }), 1)
  local fixed_parent_buf = open_java(vim.fs.joinpath(parent_fixed, 'src', 'Parent.java'))
  local fixed_opened = vim.wait(5000, function()
    return count_occurrences(read_text(fixed_log) or '', 'textDocument/didOpen') == 1
  end, 20)
  check('fixed root trusted parent file attaches', fixed_opened, true)
  check(
    'fixed root trusted parent reuses background client',
    fixed_client_id and vim.lsp.buf_is_attached(fixed_parent_buf, fixed_client_id),
    true
  )
  fixed_log_text = read_text(fixed_log) or ''
  check('fixed root parent reuse single server', count_occurrences(fixed_log_text, '\nstart\n') + (fixed_log_text:sub(1, 6) == 'start\n' and 1 or 0), 1)
  local fixed_nested_buf2 = open_java(vim.fs.joinpath(nested_fixed, 'src', 'Nested2.java'))
  vim.wait(250)
  fixed_log_text = read_text(fixed_log) or ''
  check('fixed root denied nested after reuse no didOpen', count_occurrences(fixed_log_text, 'textDocument/didOpen'), 1)
  check(
    'fixed root denied nested after reuse not attached',
    fixed_client_id and vim.lsp.buf_is_attached(fixed_nested_buf2, fixed_client_id),
    false
  )
  activation.set_trust(parent_fixed, false)
  local fixed_parent_buf2 = open_java(vim.fs.joinpath(parent_fixed, 'src', 'Parent2.java'))
  vim.wait(250)
  fixed_log_text = read_text(fixed_log) or ''
  check('revoked trusted parent does not didOpen new buffer', count_occurrences(fixed_log_text, 'textDocument/didOpen'), 1)
  check(
    'revoked trusted parent new buffer not attached',
    fixed_client_id and vim.lsp.buf_is_attached(fixed_parent_buf2, fixed_client_id),
    false
  )

  -- Even if native config replaces root_dir with a static string after setup,
  -- the attachment/reuse guard still blocks the denied nested owner.
  activation.set_trust(parent_fixed, true)
  activation.set_trust(nested_fixed, false)
  local original_root_dir = vim.lsp.config['netbeans'].root_dir
  vim.lsp.config('netbeans', { root_dir = parent_fixed })
  local fixed_nested_buf3 = open_java(vim.fs.joinpath(nested_fixed, 'src', 'Nested3.java'))
  vim.wait(250)
  fixed_log_text = read_text(fixed_log) or ''
  check('mutated static root denied nested no didOpen', count_occurrences(fixed_log_text, 'textDocument/didOpen'), 1)
  check(
    'mutated static root denied nested not attached',
    fixed_client_id and vim.lsp.buf_is_attached(fixed_nested_buf3, fixed_client_id),
    false
  )
  check('mutated static root denied nested single server', count_occurrences(fixed_log_text, '\nstart\n') + (fixed_log_text:sub(1, 6) == 'start\n' and 1 or 0), 1)
  vim.lsp.config('netbeans', { root_dir = original_root_dir })
  for _, buf in ipairs({ fixed_nested_buf, fixed_parent_buf, fixed_nested_buf2, fixed_parent_buf2, fixed_nested_buf3 }) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  stop_clients()

  -- Mutated static root config with no existing client: the on_init guard
  -- detaches the denied owner buffer before initialization can send didOpen.
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-denied-owner-mutated-new')
  local jdk_mut_new = make_fake_jdk21('denied-owner-mutated-new-jdk21')
  local parent_mut_new, nested_mut_new = make_fixture('denied-owner-mutated-new')
  local mut_new_launcher, mut_new_log = make_server('denied-owner-mutated-new')
  plugin.setup({
    profile = 'core',
    launcher = mut_new_launcher,
    jdk_home = jdk_mut_new,
    progress = false,
    activation = { trust = true },
    lsp = {
      root_dir = parent_mut_new,
    },
  })
  local mut_new_original_root = vim.lsp.config['netbeans'].root_dir
  vim.lsp.config('netbeans', { root_dir = parent_mut_new })
  local mut_new_buf = open_java(vim.fs.joinpath(nested_mut_new, 'src', 'Nested.java'))
  vim.wait(500, function()
    return (read_text(mut_new_log) or ''):find('initialized', 1, true) ~= nil
  end, 20)
  vim.wait(200)
  local mut_new_log_text = read_text(mut_new_log) or ''
  check('mutated static root new client no didOpen', mut_new_log_text:find('textDocument/didOpen', 1, true), nil)
  local mut_new_attached = false
  for _, client in ipairs(vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true })) do
    if vim.lsp.buf_is_attached(mut_new_buf, client.id) then
      mut_new_attached = true
    end
  end
  check('mutated static root new client buffer detached', mut_new_attached, false)
  vim.lsp.config('netbeans', { root_dir = mut_new_original_root })
  vim.api.nvim_buf_delete(mut_new_buf, { force = true })
  local mut_new_stopped = vim.wait(2000, function()
    return #vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }) == 0
  end, 20)
  check('mutated static root denied new client stopped', mut_new_stopped, true)
end

local function test_reuse_client_semantics()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-reuse-client-semantics')
  local jdk21 = make_fake_jdk21('reuse-semantics-jdk21')
  local folder = { uri = vim.uri_from_fname(tmp), name = 'fixture' }
  local plugin = require('netbeans_lsp')
  local user_calls = 0
  local user_result = false

  local function setup(reuse)
    plugin.setup({
      profile = 'core',
      launcher = '/bin/sh',
      jdk_home = jdk21,
      progress = false,
      activation = { trust = false },
      lsp = { reuse_client = reuse },
    })
    return vim.lsp.config['netbeans'].reuse_client
  end
  local function client(original_config, runtime_folders)
    return {
      name = 'netbeans',
      config = original_config,
      workspace_folders = runtime_folders,
      is_stopped = function()
        return false
      end,
    }
  end

  local reuse = setup(nil)
  local rootless_config = { name = 'netbeans' }
  check(
    'rootless buffer does not reuse originally rooted client after runtime folders cleared',
    reuse(client({ workspace_folders = { folder } }, {}), rootless_config, 0),
    false
  )
  check(
    'rootless buffer does not reuse originally root_dir rooted client',
    reuse(client({ root_dir = tmp }, {}), rootless_config, 0),
    false
  )
  check(
    'rootless buffer reuses originally rootless client after runtime folder added',
    reuse(client({}, { folder }), rootless_config, 0),
    true
  )
  check(
    'rootless buffer reuses originally rootless client with empty runtime folders',
    reuse(client({}, {}), rootless_config, 0),
    true
  )

  reuse = setup(function()
    user_calls = user_calls + 1
    return user_result
  end)
  check(
    'explicit reuse predicate result preserved when false',
    reuse(client({}, {}), rootless_config, 0),
    false
  )
  user_result = true
  check(
    'explicit reuse predicate result preserved when true',
    reuse(client({}, {}), rootless_config, 0),
    true
  )
  check('explicit reuse predicate called for each reuse check', user_calls, 2)
end

local function test_native_root_override()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-native-root-override')
  local jdk21 = make_fake_jdk21('native-override-jdk21')
  local configured = touch_dir(vim.fs.joinpath(tmp, 'native-configured-root'))
  write_file(vim.fs.joinpath(configured, 'pom.xml'), { '<project></project>' })
  write_file(vim.fs.joinpath(configured, 'src', 'Configured.java'), { 'class Configured {}' })
  local discovered = touch_dir(vim.fs.joinpath(tmp, 'native-discovered-root'))
  write_file(vim.fs.joinpath(discovered, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(discovered, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(discovered, 'src', 'Main.java'), { 'class Main {}' })
  activation.set_trust(configured, true)
  activation.set_trust(discovered, false)
  local log_path = vim.fs.joinpath(tmp, 'native-override.log')
  local server_script = vim.fs.joinpath(tmp, 'native_override_fake_lsp.lua')
  make_fake_server_script(server_script, log_path)
  local launcher = vim.fs.joinpath(tmp, 'native-override-launcher')
  write_file(launcher, {
    '#!/bin/sh',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(launcher, 'rwxr-xr-x')
  vim.lsp.config('netbeans', { root_dir = configured })
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk21,
    progress = false,
    activation = { trust = true },
  })
  check('native root_dir policy captured', plugin.config.root_policy.mode, 'root_dir')
  check('native root_dir policy source', plugin.config.root_policy.source, 'native root_dir')
  check('native root_dir policy value', plugin.config.root_policy.root_dir, configured)
  activation.reset()
  check('native root override background activation accepted', activation.activate(discovered, plugin.config.options), true)
  local initialized = vim.wait(5000, function()
    return (read_text(log_path) or ''):find('initialized', 1, true) ~= nil
  end, 20)
  check('native root override background started', initialized, true)
  local clients = vim.lsp.get_clients({ name = 'netbeans' })
  check('native root override background client root', clients[1] and clients[1].config.root_dir, activation.canonical(configured))
  check('native root override background single client', #clients, 1)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(configured, 'src', 'Configured.java'))
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  local attached = vim.wait(5000, function()
    return (read_text(log_path) or ''):find('textDocument/didOpen', 1, true) ~= nil
  end, 20)
  check('native root override foreground attaches to same client', attached, true)
  local log_text = read_text(log_path) or ''
  local starts = select(2, log_text:gsub('start\n', ''))
  check('native root override single server process', starts, 1)
  check('native root override single client after open', #vim.lsp.get_clients({ name = 'netbeans' }), 1)
  for _, client in ipairs(vim.lsp.get_clients({ name = 'netbeans' })) do
    client:stop(1000)
  end
  vim.wait(2000, function()
    return #vim.lsp.get_clients({ name = 'netbeans' }) == 0
  end, 20)
  vim.api.nvim_buf_delete(buf, { force = true })
end

local function run()
  test_discovery()
  test_trust()
  test_activation_selection()
  test_background_native_lsp()
  test_root_dir_trust_gate()
  test_trust_revocation_and_disable()
  test_trust_concurrency()
  test_vim_enter_gradle_provisioning()
  test_workspace_root_convergence()
  test_root_policy_dynamic_and_markers()
  test_workspace_folders_trust()
  test_nil_root_and_mutable_workspace_trust()
  test_trust_commands_fixed_root()
  test_trust_commands_nested_workspaces()
  test_denied_file_owner_trust()
  test_reuse_client_semantics()
  test_native_root_override()
end
run()

vim.env.HOME = saved_env.HOME
vim.env.JAVA_HOME = saved_env.JAVA_HOME
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME
vim.notify = original_notify
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('ACTIVATION PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d activation checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
