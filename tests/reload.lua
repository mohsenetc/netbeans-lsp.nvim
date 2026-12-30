--- Phase 2.9 checks: build-file reload marker detection, project targeting,
--- prompt/headless/auto behavior, lifecycle cleanup, and config validation.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/reload.lua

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
  vim.fn.writefile(lines or { '// test' }, path)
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
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
  PATH = vim.env.PATH,
}
vim.env.HOME = vim.fs.joinpath(tmp, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(tmp, 'config')

local notifications = {}
local original_notify = vim.notify
vim.notify = function(msg, level)
  notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end

local function last_notification_contains(text)
  for index = #notifications, 1, -1 do
    if notifications[index].msg:find(text, 1, true) then
      return true
    end
  end
  return false
end

local config = require('netbeans_lsp.config')
local activation = require('netbeans_lsp.activation')
local reload = require('netbeans_lsp.reload')
local commands = require('netbeans_lsp.commands')
local index = require('netbeans_lsp.index')
local plugin = require('netbeans_lsp')
commands.setup({})

-- Configuration and markers --------------------------------------------------

local default_cfg = config.resolve({ profile = 'core' })
check('default reload enabled', default_cfg.reload.enabled, true)
check('default reload prompt', default_cfg.reload.prompt, true)
for _, marker in ipairs({
  'pom.xml',
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
  'gradle.properties',
  'gradle-wrapper.properties',
  'libs.versions.toml',
  '.mvn/maven.config',
  '.mvn/jvm.config',
}) do
  check('default reload marker ' .. marker, vim.tbl_contains(config.RELOAD_MARKERS, marker), true)
end
local custom_cfg = config.resolve({ reload = { markers = { 'custom.build' } } })
check(
  'custom reload markers override defaults',
  vim.inspect(config.reload_markers(custom_cfg)),
  vim.inspect({ 'custom.build' })
)
local _, bad_enabled = config.resolve({ reload = { enabled = 'yes' } })
check(
  'invalid reload.enabled rejected',
  type(bad_enabled) == 'string' and bad_enabled:find('reload.enabled', 1, true) ~= nil,
  true
)
local _, bad_prompt = config.resolve({ reload = { prompt = 'yes' } })
check(
  'invalid reload.prompt rejected',
  type(bad_prompt) == 'string' and bad_prompt:find('reload.prompt', 1, true) ~= nil,
  true
)
local _, bad_markers = config.resolve({ reload = { markers = { 'pom.xml', 2 } } })
check(
  'invalid reload.markers rejected',
  type(bad_markers) == 'string' and bad_markers:find('reload.markers', 1, true) ~= nil,
  true
)

local project_a = touch_dir(vim.fs.joinpath(tmp, 'reload-a'))
local project_b = touch_dir(vim.fs.joinpath(tmp, 'reload-b'))
local project_stopped = touch_dir(vim.fs.joinpath(tmp, 'reload-stopped'))
local project_pending = touch_dir(vim.fs.joinpath(tmp, 'reload-pending'))
local project_unowned = touch_dir(vim.fs.joinpath(tmp, 'reload-unowned'))
local native_root = touch_dir(vim.fs.joinpath(tmp, 'reload-native-ws'))
local native_child = touch_dir(vim.fs.joinpath(native_root, 'app'))
write_file(vim.fs.joinpath(project_a, 'pom.xml'), { '<project></project>' })
write_file(vim.fs.joinpath(project_b, 'build.gradle'), { '' })
write_file(vim.fs.joinpath(native_child, 'build.gradle'), { '' })

local reactor_root = touch_dir(vim.fs.joinpath(tmp, 'reload-reactor'))
local reactor_app = touch_dir(vim.fs.joinpath(reactor_root, 'app'))
local reactor_standalone = touch_dir(vim.fs.joinpath(reactor_root, 'standalone'))
write_file(vim.fs.joinpath(reactor_root, 'pom.xml'), {
  '<project><modules><module>app</module></modules></project>',
})
write_file(vim.fs.joinpath(reactor_app, 'pom.xml'), { '<project></project>' })
write_file(vim.fs.joinpath(reactor_standalone, 'pom.xml'), { '<project></project>' })
local gradle_reactor = touch_dir(vim.fs.joinpath(tmp, 'reload-gradle-reactor'))
local gradle_sub = touch_dir(vim.fs.joinpath(gradle_reactor, 'sub'))
local gradle_independent = touch_dir(vim.fs.joinpath(gradle_reactor, 'nested'))
write_file(vim.fs.joinpath(gradle_reactor, 'settings.gradle'), { '' })
write_file(vim.fs.joinpath(gradle_sub, 'build.gradle'), { '' })
write_file(vim.fs.joinpath(gradle_independent, 'settings.gradle'), { '' })
local explicit_native_root = touch_dir(vim.fs.joinpath(tmp, 'reload-explicit-native'))
local explicit_native_child = touch_dir(vim.fs.joinpath(explicit_native_root, 'independent'))
write_file(vim.fs.joinpath(explicit_native_root, 'settings.gradle'), { '' })
write_file(vim.fs.joinpath(explicit_native_child, 'pom.xml'), { '<project></project>' })

activation.save_trust({ projects = {} })
for _, trusted_root in ipairs({
  project_a,
  project_b,
  native_root,
  native_child,
  reactor_root,
  reactor_app,
  reactor_standalone,
  gradle_reactor,
  gradle_sub,
  gradle_independent,
  explicit_native_root,
  explicit_native_child,
}) do
  activation.set_trust(trusted_root, true)
end

local marker_paths = {
  { project_a .. '/pom.xml', 'pom.xml' },
  { project_a .. '/build.gradle', 'build.gradle' },
  { project_a .. '/build.gradle.kts', 'build.gradle.kts' },
  { project_a .. '/settings.gradle', 'settings.gradle' },
  { project_a .. '/settings.gradle.kts', 'settings.gradle.kts' },
  { project_a .. '/gradle.properties', 'gradle.properties' },
  { project_a .. '/gradle/wrapper/gradle-wrapper.properties', 'gradle-wrapper.properties' },
  { project_a .. '/gradle/libs.versions.toml', 'libs.versions.toml' },
  { project_a .. '/.mvn/maven.config', '.mvn/maven.config' },
  { project_a .. '/.mvn/jvm.config', '.mvn/jvm.config' },
}
for _, item in ipairs(marker_paths) do
  check('marker matches ' .. item[2], reload.marker_for(item[1], default_cfg), item[2])
end
check('non-marker java file ignored', reload.marker_for(project_a .. '/src/Main.java', default_cfg), nil)
check('non-marker readme ignored', reload.marker_for(project_a .. '/README.md', default_cfg), nil)
check('marker suffix must match exactly', reload.marker_for(project_a .. '/pom.xml.bak', default_cfg), nil)
check('custom marker matches', reload.marker_for(project_a .. '/sub/custom.build', custom_cfg), 'custom.build')
check('custom marker config excludes default markers', reload.marker_for(project_a .. '/pom.xml', custom_cfg), nil)

-- Client fixture and event stubs ---------------------------------------------

local fake_clients = {}
local saved_get_clients = vim.lsp.get_clients
vim.lsp.get_clients = function(filter)
  filter = filter or {}
  if filter.name ~= nil and filter.name ~= 'netbeans' then
    return {}
  end
  local out = {}
  for _, client in ipairs(fake_clients) do
    if filter._uninitialized or client.initialized ~= false then
      out[#out + 1] = client
    end
  end
  return out
end

local function make_client(id, root, opts)
  opts = opts or {}
  local client = {
    id = id,
    name = 'netbeans',
    initialized = opts.initialized ~= false,
    config = { root_dir = root },
    _stopped = opts.stopped == true,
    _stop_calls = 0,
  }
  function client:is_stopped()
    return self._stopped
  end
  function client:stop()
    self._stop_calls = self._stop_calls + 1
    self._stopped = true
  end
  return client
end

local client_a = make_client(9401, project_a)
local client_b = make_client(9402, project_b)
local client_native = make_client(9403, native_root)
local client_stopped = make_client(9404, project_stopped, { stopped = true })
local client_pending = make_client(9405, project_pending, { initialized = false })
fake_clients = { client_a, client_b, client_native, client_stopped, client_pending }

local saved_reload = commands.reload
local reload_calls = {}
commands.reload = function(args, opts)
  reload_calls[#reload_calls + 1] = { args = args, opts = opts }
  return true
end

local saved_list_uis = vim.api.nvim_list_uis
local saved_ui_select = vim.ui.select
local ui_available = false
vim.api.nvim_list_uis = function()
  return ui_available and { {} } or {}
end

local select_calls = {}
local select_handler
vim.ui.select = function(items, opts, on_choice)
  select_calls[#select_calls + 1] = { items = items, opts = opts, on_choice = on_choice }
  if select_handler then
    select_handler(items, opts, on_choice)
  end
end

local function reset_counts()
  notifications = {}
  reload_calls = {}
  select_calls = {}
end

local function write_buffer(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { '// test' })
  vim.bo[buf].modified = true
  vim.api.nvim_set_current_buf(buf)
  vim.cmd('silent write')
  return buf
end

local function run_event_for_buffer(buf, event)
  vim.api.nvim_exec_autocmds(event, { buffer = buf, modeline = false })
end

-- Lifecycle ------------------------------------------------------------------

local prompt_cfg = config.resolve({ profile = 'core', reload = { enabled = true, prompt = true } })
local disabled_cfg = config.resolve({ profile = 'core', reload = { enabled = false } })

reload.setup(prompt_cfg)
local write_autocmds = vim.api.nvim_get_autocmds({ group = 'NetBeansLspReload', event = 'BufWritePost' })
local shell_autocmds = vim.api.nvim_get_autocmds({
  group = 'NetBeansLspReload',
  event = 'FileChangedShellPost',
})
check('setup registers BufWritePost autocmd', #write_autocmds >= 1, true)
check('setup registers FileChangedShellPost autocmd', #shell_autocmds >= 1, true)

reload.setup(disabled_cfg)
local ok_disabled, disabled_autocmds = pcall(vim.api.nvim_get_autocmds, { group = 'NetBeansLspReload' })
check('disabled reload removes autocmds', ok_disabled and #disabled_autocmds or 0, 0)
reset_counts()
write_file(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('disabled reload on_file_change returns nil', reload.on_file_change(project_a .. '/pom.xml'), nil)
check('disabled reload emits no prompt', #select_calls, 0)
check('disabled reload performs no reload', #reload_calls, 0)
check('disabled reload emits no notification', #notifications, 0)

-- Ignored paths and non-active projects --------------------------------------
reload.setup(prompt_cfg)
ui_available = false
reset_counts()
write_buffer(vim.fs.joinpath(project_a, 'src', 'Main.java'), { 'class Main {}' })
check('non-marker write emits no notification', #notifications, 0)
check('non-marker write performs no reload', #reload_calls, 0)

write_buffer(vim.fs.joinpath(project_stopped, 'pom.xml'), { '<project/>' })
check('stopped client project ignored', #notifications, 0)
check('stopped client project no prompt', #select_calls, 0)

write_buffer(vim.fs.joinpath(project_pending, 'pom.xml'), { '<project/>' })
check('pending client project ignored', #notifications, 0)
check('pending client project no prompt', #select_calls, 0)

write_buffer(vim.fs.joinpath(project_unowned, 'pom.xml'), { '<project/>' })
check('unowned project ignored', #notifications, 0)

-- Headless prompt=true notifies without blocking and never reloads.
reset_counts()
write_buffer(vim.fs.joinpath(project_b, 'build.gradle'), { '' })
check('headless reload notification mentions marker', last_notification_contains('build.gradle'), true)
check('headless reload notification mentions path', last_notification_contains(project_b .. '/build.gradle'), true)
check('headless reload notification mentions project root', last_notification_contains(project_b), true)
check('headless reload notification suggests command', last_notification_contains(':NbReload'), true)
check('headless reload does not prompt', #select_calls, 0)
check('headless reload does not reload', #reload_calls, 0)

-- Native explicit root containment picks the client root, not nested build dir.
reset_counts()
write_buffer(vim.fs.joinpath(native_child, 'build.gradle'), { '' })
check('native-root build change notifies', last_notification_contains(native_root), true)
check('native-root build change uses client root', reload.find_project(native_child .. '/build.gradle'), native_root)

-- Nested active roots select the deepest matching client root.
local client_child = make_client(9406, native_child)
fake_clients = { client_a, client_b, client_native, client_child }
check('nested roots choose deepest active client', reload.find_project(native_child .. '/build.gradle'), native_child)

-- Reactor modules and explicit native workspaces remain owned; inactive
-- independent nested builds are not claimed by an active ancestor.
local client_reactor = make_client(9407, reactor_root)
local client_gradle_reactor = make_client(9408, gradle_reactor)
local client_explicit_native = make_client(9409, explicit_native_root)
fake_clients = { client_a, client_b, client_native, client_reactor }
ui_available = false
check('reactor module maps to active aggregator root', reload.find_project(reactor_app .. '/pom.xml'), reactor_root)
check(
  'inactive independent maven child is not claimed',
  reload.find_project(reactor_standalone .. '/pom.xml'),
  nil
)
reset_counts()
write_buffer(reactor_app .. '/pom.xml', { '<project/>' })
check('reactor module build change notifies aggregator', last_notification_contains(reactor_root), true)
reset_counts()
write_buffer(reactor_standalone .. '/pom.xml', { '<project/>' })
check('inactive independent maven child emits no notification', #notifications, 0)
check('inactive independent maven child performs no reload', #reload_calls, 0)
check(
  'gradle subproject maps to active settings root',
  reload.find_project(gradle_sub .. '/build.gradle', { clients = { client_gradle_reactor } }),
  gradle_reactor
)
check(
  'inactive independent gradle child is not claimed',
  reload.find_project(gradle_independent .. '/settings.gradle', { clients = { client_gradle_reactor } }),
  nil
)
local saved_plugin_config = plugin.config
plugin.config = { root_policy = { mode = 'root_dir', root_dir = explicit_native_root } }
check(
  'explicit native root owns nested independent build',
  reload.find_project(explicit_native_child .. '/pom.xml', { clients = { client_explicit_native } }),
  explicit_native_root
)
plugin.config = saved_plugin_config
check(
  'build root without explicit policy ignores nested independent build',
  reload.find_project(explicit_native_child .. '/pom.xml', { clients = { client_explicit_native } }),
  nil
)

-- A delayed prompt is discarded if a more specific nested client becomes owner.
local client_reactor_app = make_client(9412, reactor_app)
fake_clients = { client_reactor }
ui_available = true
reset_counts()
local nested_prompt
select_handler = function(items, _, on_choice)
  nested_prompt = { items = items, on_choice = on_choice }
end
write_buffer(reactor_app .. '/pom.xml', { '<project/>' })
check('nested-arrival prompt opened', #select_calls, 1)
check(
  'nested-arrival prompt started for ancestor',
  select_calls[1].opts.prompt:find(reactor_root, 1, true) ~= nil,
  true
)
fake_clients = { client_reactor, client_reactor_app }
check('nested client becomes path owner', reload.find_project(reactor_app .. '/pom.xml'), reactor_app)
nested_prompt.on_choice(nested_prompt.items[1])
check('stale ancestor prompt discarded after nested client', #reload_calls, 0)
ui_available = false
fake_clients = { client_a, client_b, client_native, client_child }

-- UI prompt accept/decline/cancel -------------------------------------------
ui_available = true
reset_counts()
select_handler = function(items, _, on_choice)
  on_choice(items[1])
end
write_buffer(vim.fs.joinpath(project_b, 'build.gradle'), { '' })
check('prompt accept opens one prompt', #select_calls, 1)
check('prompt contains marker and path', select_calls[1].opts.prompt:find('build.gradle', 1, true) ~= nil and select_calls[1].opts.prompt:find(project_b .. '/build.gradle', 1, true) ~= nil, true)
check('prompt contains project root', select_calls[1].opts.prompt:find(project_b, 1, true) ~= nil, true)
check('prompt offers reload choice', vim.inspect(select_calls[1].items), vim.inspect({ 'Reload project', 'Not now' }))
check('prompt accept calls reload once', #reload_calls, 1)
check('prompt accept passes nil args', reload_calls[1].args, nil)
check('prompt accept targets exact project root', reload_calls[1].opts and reload_calls[1].opts.root, project_b)
check('prompt accept emits no failure notification', last_notification_contains('status action failed'), false)

reset_counts()
select_handler = function(items, _, on_choice)
  on_choice(items[2])
end
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('prompt decline opens prompt', #select_calls, 1)
check('prompt decline does not reload', #reload_calls, 0)

reset_counts()
select_handler = function(_, _, on_choice)
  on_choice(nil)
end
write_buffer(vim.fs.joinpath(project_a, 'settings.gradle'), { '' })
check('prompt cancel opens prompt', #select_calls, 1)
check('prompt cancel does not reload', #reload_calls, 0)

-- Nested client root prompt targets deepest root.
reset_counts()
select_handler = function(items, _, on_choice)
  on_choice(items[1])
end
write_buffer(vim.fs.joinpath(native_child, 'build.gradle'), { '' })
check('nested prompt accept targets child root', reload_calls[1] and reload_calls[1].opts.root, native_child)

-- Native explicit root (single parent client) targets parent root.
fake_clients = { client_a, client_b, client_native }
reset_counts()
write_buffer(vim.fs.joinpath(native_child, 'build.gradle'), { '' })
check('native prompt accept targets native client root', reload_calls[1] and reload_calls[1].opts.root, native_root)

-- In-flight prompt suppression and re-prompt after resolution ----------------
reset_counts()
local pending_prompt
select_handler = function(items, _, on_choice)
  pending_prompt = { items = items, on_choice = on_choice }
end
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('async prompt opened', #select_calls, 1)
write_buffer(vim.fs.joinpath(project_a, 'build.gradle'), { '' })
check('second write while prompt pending deduplicated', #select_calls, 1)
check('pending prompt not yet reloaded', #reload_calls, 0)
pending_prompt.on_choice(pending_prompt.items[1])
check('accepted pending prompt reloads root', #reload_calls, 1)
check('accepted pending prompt target root', reload_calls[1].opts and reload_calls[1].opts.root, project_a)
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('new write after accepted prompt prompts again', #select_calls, 2)
pending_prompt.on_choice(pending_prompt.items[2])

-- Revoking trust while a prompt is open blocks the destructive reload.
activation.set_trust(project_a, true)
reset_counts()
pending_prompt = nil
select_handler = function(items, _, on_choice)
  pending_prompt = { items = items, on_choice = on_choice }
end
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('trust revocation prompt opened', #select_calls, 1)
activation.set_trust(project_a, false)
pending_prompt.on_choice(pending_prompt.items[1])
check('revoked trust blocks accepted prompt reload', #reload_calls, 0)
check('revoked trust prompt warns', last_notification_contains('not trusted'), true)
activation.set_trust(project_a, true)

-- Revoking a secondary configured/active workspace folder also blocks reload.
local secondary_ws = touch_dir(vim.fs.joinpath(tmp, 'reload-secondary-workspace'))
activation.set_trust(project_a, true)
activation.set_trust(secondary_ws, true)
local saved_lsp_netbeans = vim.lsp.config['netbeans']
vim.lsp.config['netbeans'] = vim.tbl_extend(
  'force',
  type(saved_lsp_netbeans) == 'table' and saved_lsp_netbeans or {},
  { workspace_folders = { secondary_ws } }
)
ui_available = true
reset_counts()
pending_prompt = nil
select_handler = function(items, _, on_choice)
  pending_prompt = { items = items, on_choice = on_choice }
end
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('secondary workspace prompt opened', #select_calls, 1)
activation.set_trust(secondary_ws, false)
pending_prompt.on_choice(pending_prompt.items[1])
check('secondary workspace revocation blocks prompt reload', #reload_calls, 0)
check('secondary workspace revocation prompt warns', last_notification_contains('not trusted'), true)

local secondary_auto_cfg = config.resolve({
  profile = 'core',
  reload = { enabled = true, prompt = false },
})
reload.setup(secondary_auto_cfg)
ui_available = false
vim.lsp.config['netbeans'] = type(saved_lsp_netbeans) == 'table' and saved_lsp_netbeans or {}
local saved_client_a_folders = client_a.config.workspace_folders
client_a.config.workspace_folders = { secondary_ws }
reset_counts()
write_buffer(vim.fs.joinpath(project_a, 'settings.gradle'), { '' })
check('client secondary workspace revocation blocks auto reload', #reload_calls, 0)
check('client secondary workspace revocation auto warns', last_notification_contains('not trusted'), true)
client_a.config.workspace_folders = saved_client_a_folders
activation.set_trust(secondary_ws, true)
reload.setup(prompt_cfg)
ui_available = true

-- Prompt callback is ignored after setup/disable generation changes.
reset_counts()
pending_prompt = nil
select_handler = function(items, _, on_choice)
  pending_prompt = { items = items, on_choice = on_choice }
end
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('stale prompt opened', #select_calls, 1)
reload.setup(prompt_cfg)
check('old prompt target still captured', type(pending_prompt), 'table')
pending_prompt.on_choice(pending_prompt.items[1])
check('stale generation callback does not reload', #reload_calls, 0)

-- FileChangedShellPost event is wired to the same detection.
reset_counts()
ui_available = false
local external_buf = vim.fn.bufadd(vim.fs.joinpath(project_b, 'settings.gradle.kts'))
vim.fn.bufload(external_buf)
vim.api.nvim_buf_set_lines(external_buf, 0, -1, false, { '' })
run_event_for_buffer(external_buf, 'FileChangedShellPost')
check('FileChangedShellPost detects marker', last_notification_contains(project_b .. '/settings.gradle.kts'), true)
check('FileChangedShellPost does not reload in headless prompt', #reload_calls, 0)

-- reload.prompt=false auto-reloads the project without prompting.
local auto_cfg = config.resolve({ profile = 'core', reload = { enabled = true, prompt = false } })
reload.setup(auto_cfg)
-- Revoking trust before an automatic reload also blocks destructive work.
activation.set_trust(project_b, false)
reset_counts()
write_buffer(vim.fs.joinpath(project_b, 'pom.xml'), { '<project/>' })
check('revoked trust blocks auto reload', #reload_calls, 0)
check('revoked trust auto warns', last_notification_contains('not trusted'), true)
activation.set_trust(project_b, true)
ui_available = true
select_handler = function()
  error('prompt should not be called when reload.prompt=false')
end
reset_counts()
write_buffer(vim.fs.joinpath(project_b, 'build.gradle'), { '' })
check('auto reload skips prompt', #select_calls, 0)
check('auto reload runs once', #reload_calls, 1)
check('auto reload target root', reload_calls[1] and reload_calls[1].opts.root, project_b)

-- Headless auto reload also skips notifications/prompting.
ui_available = false
reset_counts()
write_buffer(vim.fs.joinpath(project_a, 'gradle.properties'), { 'org.gradle.caching=true' })
check('headless auto reload runs', #reload_calls, 1)
check('headless auto reload target root', reload_calls[1] and reload_calls[1].opts.root, project_a)
check('headless auto reload does not prompt', #select_calls, 0)

-- Custom reload marker configuration triggers auto reload.
local custom_auto_cfg = config.resolve({
  profile = 'core',
  reload = { enabled = true, prompt = false, markers = { 'custom.build' } },
})
reload.setup(custom_auto_cfg)
reset_counts()
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('custom markers ignore default pom.xml', #reload_calls, 0)
write_buffer(vim.fs.joinpath(project_a, 'custom.build'), { '' })
check('custom marker triggers reload', #reload_calls, 1)
check('custom marker targets project', reload_calls[1] and reload_calls[1].opts.root, project_a)

-- Executing the emitted headless :NbReload hint targets the exact active root.
do
  local hint_ancestor = touch_dir(vim.fs.joinpath(tmp, 'reload-hint-ancestor'))
  local hint_child = touch_dir(vim.fs.joinpath(hint_ancestor, 'native'))
  write_file(vim.fs.joinpath(hint_ancestor, 'pom.xml'), {
    '<project><modules><module>native</module></modules></project>',
  })
  write_file(vim.fs.joinpath(hint_child, 'pom.xml'), { '<project></project>' })
  local client_ancestor = make_client(9410, hint_ancestor)
  local client_hint_child = make_client(9411, hint_child)
  fake_clients = { client_ancestor, client_hint_child }
  reload.setup(prompt_cfg)
  ui_available = false
  reset_counts()
  write_buffer(vim.fs.joinpath(hint_child, 'pom.xml'), { '<project/>' })
  local hint_cmd
  for _, note in ipairs(notifications) do
    local captured = note.msg:match('Run :NbReload (.-) to reimport%.')
    if captured then
      hint_cmd = captured
      break
    end
  end
  check('headless hint emitted for native child', type(hint_cmd), 'string')
  check('headless hint names exact child root', hint_cmd and hint_cmd:find(hint_child, 1, true) ~= nil, true)
  local saved_index_clear = index.clear
  local saved_start_project = plugin._start_project_after_preflight
  local our_reload_stub = commands.reload
  local cleared_hint = {}
  local started_hint = {}
  index.clear = function(root)
    cleared_hint[#cleared_hint + 1] = root
    return true, { cleared = true }
  end
  plugin._start_project_after_preflight = function(root, cfg, done)
    local _cfg, _done = cfg, done
    started_hint[#started_hint + 1] = root
    return 'pending'
  end
  commands.reload = saved_reload
  vim.cmd('NbReload ' .. hint_cmd)
  check('emitted hint clears exact native child', vim.inspect(cleared_hint), vim.inspect({ hint_child }))
  check('emitted hint starts exact native child', vim.inspect(started_hint), vim.inspect({ hint_child }))
  check('emitted hint stops displayed child client', client_hint_child._stop_calls, 1)
  check('emitted hint leaves ancestor client running', client_ancestor._stopped, false)
  index.clear = saved_index_clear
  plugin._start_project_after_preflight = saved_start_project
  commands.reload = our_reload_stub
  fake_clients = { client_a, client_b, client_native }
end

-- Teardown removes autocmds and prevents further handling.
reload.teardown()
local ok_torn, torn_autocmds = pcall(vim.api.nvim_get_autocmds, { group = 'NetBeansLspReload' })
check('teardown removes reload autocmds', ok_torn and #torn_autocmds or 0, 0)
reset_counts()
write_buffer(vim.fs.joinpath(project_a, 'pom.xml'), { '<project/>' })
check('write after teardown does nothing', #reload_calls, 0)
check('write after teardown no notification', #notifications, 0)

-- setup() integration replaces/clears reload autocmds during failed setup -----
do
  local fake_jdk = touch_dir(vim.fs.joinpath(tmp, 'reload-jdk21'))
  write_file(vim.fs.joinpath(fake_jdk, 'release'), {
    'JAVA_VERSION="21.0.9"',
    'IMPLEMENTOR="Temurin"',
  })
  local java_bin = vim.fs.joinpath(fake_jdk, 'bin', 'java')
  write_file(java_bin, { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(java_bin, 'rwxr-xr-x')
  plugin.setup({
    profile = 'core',
    launcher = '/bin/sh',
    auto_install = false,
    progress = false,
    jdk_home = fake_jdk,
    jdk = { scan_system = false, toolchains = false },
    activation = { trust = false },
  })
  vim.lsp.enable('netbeans', false)
  plugin.setup({
    profile = 'core',
    launcher = '/bin/sh',
    auto_install = false,
    progress = false,
    jdk_home = fake_jdk,
    jdk = { scan_system = false, toolchains = false },
    reload = { enabled = true, prompt = false },
  })
  vim.lsp.enable('netbeans', false)
  local ok_setup, setup_autocmds = pcall(vim.api.nvim_get_autocmds, { group = 'NetBeansLspReload' })
  check('plugin.setup wires reload detection', ok_setup and #setup_autocmds >= 2, true)
  plugin.setup({ profile = 'invalid' })
  local ok_bad, bad_autocmds = pcall(vim.api.nvim_get_autocmds, { group = 'NetBeansLspReload' })
  check('failed plugin.setup clears reload autocmds', ok_bad and #bad_autocmds or 0, 0)
end

-- Cleanup --------------------------------------------------------------------
reload.teardown()
commands.reload = saved_reload
vim.lsp.get_clients = saved_get_clients
vim.ui.select = saved_ui_select
vim.api.nvim_list_uis = saved_list_uis
vim.notify = original_notify
vim.env.HOME = saved_env.HOME
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME
vim.env.PATH = saved_env.PATH
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('RELOAD PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d reload checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
