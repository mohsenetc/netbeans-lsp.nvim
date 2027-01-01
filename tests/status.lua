--- Phase 2.8 checks: structured and rendered status, status actions,
--- log viewing, conflict detection with JDT LS-style servers, and
--- trust-before-probe behavior for status JDK display.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/status.lua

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

local function touch_dir(path)
  vim.fn.mkdir(path, 'p')
  return path
end

local function write_executable(path, lines)
  write_file(path, lines)
  vim.fn.setfperm(path, 'rwxr-xr-x')
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local saved_env = {
  HOME = vim.env.HOME,
  JAVA_HOME = vim.env.JAVA_HOME,
  PATH = vim.env.PATH,
  GRADLE_USER_HOME = vim.env.GRADLE_USER_HOME,
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
}
vim.env.HOME = vim.fs.joinpath(tmp, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(tmp, 'config')
vim.env.GRADLE_USER_HOME = nil
vim.env.PATH = '/usr/bin:/bin:/usr/sbin:/sbin'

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

local function make_fake_jdk(name, major, version, vendor)
  local home = touch_dir(vim.fs.joinpath(tmp, name))
  write_file(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="' .. version .. '"',
    'IMPLEMENTOR="' .. (vendor or 'Temurin') .. '"',
  })
  write_executable(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  return home
end

local jdk17 = make_fake_jdk('status-jdk17', 17, '17.0.16')
local jdk21 = make_fake_jdk('status-jdk21', 21, '21.0.9')

local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local conflicts = require('netbeans_lsp.conflicts')
local plugin = require('netbeans_lsp')
local index = require('netbeans_lsp.index')
local progress = require('netbeans_lsp.progress')
local state = require('netbeans_lsp.state')
local status = require('netbeans_lsp.status')
local commands = require('netbeans_lsp.commands')

-- Stub LSP client listing so status/conflict checks are deterministic.
local fake_initialized = {}
local fake_pending_netbeans = {}
local fake_buf_clients = {}
local saved_get_clients = vim.lsp.get_clients
local function filter_fake_clients(list, filter)
  local out = {}
  for _, client in ipairs(list or {}) do
    local include = true
    if filter.name and client.name ~= filter.name then
      include = false
    end
    if include and not filter._uninitialized and client.initialized == false then
      include = false
    end
    if include then
      out[#out + 1] = client
    end
  end
  return out
end

vim.lsp.get_clients = function(filter)
  filter = filter or {}
  if filter.bufnr ~= nil then
    return filter_fake_clients(fake_buf_clients[filter.bufnr] or {}, filter)
  end
  if filter.name == 'netbeans' then
    local combined = {}
    vim.list_extend(combined, fake_initialized)
    if filter._uninitialized then
      for _, c in ipairs(fake_pending_netbeans) do
        local seen = false
        for _, existing in ipairs(combined) do
          if existing.id == c.id then
            seen = true
          end
        end
        if not seen then
          combined[#combined + 1] = c
        end
      end
    end
    return filter_fake_clients(combined, filter)
  end
  return {}
end

local function make_client(id, name, root, opts)
  opts = opts or {}
  local client = {
    id = id,
    name = name,
    config = { root_dir = root, name = name, cmd = opts.cmd },
    initialized = opts.initialized ~= false,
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

local function make_java_buffer(path)
  write_file(path, { 'class Main {}' })
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(bufnr, path)
  vim.bo[bufnr].filetype = 'java'
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { 'class Main {}' })
  return bufnr
end

local function make_gradle_project(name, wrapper_version, target)
  local root = touch_dir(vim.fs.joinpath(tmp, name))
  write_file(vim.fs.joinpath(root, 'settings.gradle'), { "rootProject.name = 'demo'" })
  write_file(vim.fs.joinpath(root, 'build.gradle'), {
    target
        and ('java { toolchain { languageVersion = JavaLanguageVersion.of(' .. target .. ') } }')
      or '',
  })
  write_file(vim.fs.joinpath(root, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-' .. wrapper_version .. '-bin.zip',
  })
  write_executable(vim.fs.joinpath(root, 'gradlew'), { '#!/bin/sh', 'exit 0' })
  local java_file = vim.fs.joinpath(root, 'src', 'main', 'java', 'Main.java')
  write_file(java_file, { 'class Main {}' })
  return root, java_file
end

local function make_maven_project(name, release)
  local root = touch_dir(vim.fs.joinpath(tmp, name))
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion>',
    '  <properties><maven.compiler.release>' .. tostring(release) .. '</maven.compiler.release></properties>',
    '</project>',
  })
  local java_file = vim.fs.joinpath(root, 'src', 'main', 'java', 'Main.java')
  write_file(java_file, { 'class Main {}' })
  return root, java_file
end

-- Setup plugin with fake server JDK but real project detection.
vim.env.JAVA_HOME = jdk17
plugin.setup({
  profile = 'full',
  launcher = '/bin/sh',
  auto_install = false,
  progress = false,
  jdk_home = jdk21,
  jdk = { scan_system = false, toolchains = false },
})
-- Status/conflict checks use deterministic fake clients; prevent FileType
-- auto-start from spawning the placeholder /bin/sh launcher.
vim.lsp.enable('netbeans', false)
plugin.config.launcher_version = '32.0.1'
activation.save_trust({ projects = {} })
check('NbStatus command exists', vim.fn.exists(':NbStatus'), 2)
check('NbLogs command exists', vim.fn.exists(':NbLogs'), 2)
check('NbRestart command exists', vim.fn.exists(':NbRestart'), 2)
check('NbReload command exists', vim.fn.exists(':NbReload'), 2)

-- Gradle project status ------------------------------------------------------

local gradle_root, gradle_java = make_gradle_project('status-gradle', '8.3', 17)
activation.set_trust(gradle_root, true)
local gradle_buf = make_java_buffer(gradle_java)
vim.api.nvim_set_current_buf(gradle_buf)

package.loaded['maven'] = {}
package.loaded['overseer'] = {}

local gradle_info = status.collect({ bufnr = gradle_buf })
check('status gradle server stopped without client', gradle_info.server.state, 'stopped')
check('status gradle server label', gradle_info.server.label, 'Stopped')
check('status gradle version', gradle_info.version, '32.0.1')
check('status gradle server JDK label', gradle_info.server_jdk.label, 'Temurin 21')
check('status gradle project root', gradle_info.project.root, gradle_root)
check('status gradle build kind', gradle_info.build_system.kind, 'gradle')
check('status gradle build label', gradle_info.build_system.label, 'Gradle 8.3')
check('status gradle runtime JDK label', gradle_info.gradle_jdk.label, 'Temurin 17')
check('status gradle runtime home', gradle_info.gradle_jdk.home, jdk17)
check('status gradle java target', gradle_info.java_target.major, 17)
check('status gradle java target label', gradle_info.java_target.label, '17')
check('status gradle indexing unknown without client', gradle_info.indexing.label ~= nil and gradle_info.indexing.state, 'unknown')
check('status gradle maven plugin available', gradle_info.maven_plugin.label, 'Available')
check('status gradle plugin available', gradle_info.gradle_plugin.label, 'Available')
check('status gradle diagnostics no errors', gradle_info.diagnostics.errors, 0)
check('status gradle diagnostics label', gradle_info.diagnostics.label, '0 errors')

local rendered = status.render(gradle_info)
for _, expected in ipairs({
  'NetBeans Java',
  'Server          Stopped',
  'Version         32.0.1',
  'Server JDK      Temurin 21',
  'Build system    Gradle 8.3',
  'Gradle JDK      Temurin 17',
  'Java target     17',
  'Indexing        unknown',
  'Maven plugin    Available',
  'Gradle plugin   Available',
  'Diagnostics     0 errors',
  '[r] Restart    [l] Logs    [i] Reimport',
}) do
  check('rendered status contains ' .. expected, rendered:find(expected, 1, true) ~= nil, true)
end

-- Missing plugins and disabled core profile.
package.loaded['maven'] = nil
package.loaded['overseer'] = nil
local missing_plugins = status.collect({ bufnr = gradle_buf })
check('missing maven plugin reported', missing_plugins.maven_plugin.label, 'Missing')
check('missing gradle plugin reported', missing_plugins.gradle_plugin.label, 'Missing')
local core_cfg = config.resolve({ profile = 'core', launcher = '/bin/sh', auto_install = false })
local disabled_plugins = status.collect({ bufnr = gradle_buf, cfg = core_cfg })
check('core maven plugin disabled', disabled_plugins.maven_plugin.label, 'Disabled')
check('core gradle plugin disabled', disabled_plugins.gradle_plugin.label, 'Disabled')

-- Indexing states through a fake active client.
local netbeans_client = make_client(9101, 'netbeans', gradle_root)
fake_initialized = { netbeans_client }
progress.on_progress(9101, { token = 'indexing', value = { kind = 'begin', title = 'Scanning project' } })
local running_info = status.collect({ bufnr = gradle_buf })
check('status running client server', running_info.server.label, 'Running')
check('status in-progress indexing', running_info.indexing.state, 'in_progress')
check('status in-progress includes phase', running_info.indexing.label:find('Scanning project', 1, true) ~= nil, true)
progress.mark_indexed(9101, 'Indexing completed.')
local indexed_info = status.collect({ bufnr = gradle_buf })
check('status indexing complete', indexed_info.indexing.label, 'Complete')
progress.client_state(9101).failures = { { name = 'Priming', lines = { 'boom' }, log = '/tmp/log' } }
local failed_info = status.collect({ bufnr = gradle_buf })
check('status indexing failure shown', failed_info.indexing.state, 'failed')
check('status indexing failure label', failed_info.indexing.label, 'Failed (1 failure)')
progress.client_state(9101).failures = nil

-- Diagnostics counting on project Java buffers.
local diag_ns = vim.api.nvim_create_namespace('netbeans-lsp.nvim-status-test')
vim.diagnostic.set(diag_ns, gradle_buf, {
  { lnum = 0, col = 0, severity = vim.diagnostic.severity.ERROR, message = 'error one' },
  { lnum = 0, col = 1, severity = vim.diagnostic.severity.ERROR, message = 'error two' },
  { lnum = 0, col = 2, severity = vim.diagnostic.severity.WARN, message = 'warning one' },
})
local diag_info = status.collect({ bufnr = gradle_buf })
check('status diagnostics errors count', diag_info.diagnostics.errors, 2)
check('status diagnostics warnings count', diag_info.diagnostics.warnings, 1)
check('status diagnostics label', diag_info.diagnostics.label, '2 errors, 1 warning')
vim.diagnostic.reset(diag_ns, gradle_buf)

-- Maven project status -------------------------------------------------------
local maven_root, maven_java = make_maven_project('status-maven', 11)
activation.set_trust(maven_root, true)
local maven_buf = make_java_buffer(maven_java)
fake_initialized = {}
vim.api.nvim_set_current_buf(maven_buf)
local maven_info = status.collect({ bufnr = maven_buf })
check('status maven build kind', maven_info.build_system.kind, 'maven')
check('status maven build label', maven_info.build_system.label, 'Maven')
check('status maven java target', maven_info.java_target.label, '11')
check('status maven gradle jdk not used', maven_info.gradle_jdk.label, 'not used (Maven)')
check('status maven project root', maven_info.project.root, maven_root)

-- Incompatible Gradle runtime is surfaced as an error.
vim.env.JAVA_HOME = nil
local incompatible_root = make_gradle_project('status-incompatible', '8.3', 17)
activation.set_trust(incompatible_root, true)
local incompatible_buf = make_java_buffer(vim.fs.joinpath(incompatible_root, 'src', 'main', 'java', 'Main.java'))
local incompatible_info = status.collect({ bufnr = incompatible_buf })
check('status incompatible gradle runtime state', incompatible_info.gradle_jdk.state, 'error')
check(
  'status incompatible gradle runtime error text',
  incompatible_info.gradle_jdk.label:find('no compatible JDK', 1, true) ~= nil,
  true
)
vim.env.JAVA_HOME = jdk17

-- Untrusted project must not invoke gradle_jdk resolver callback or probe.
local untrusted_root, untrusted_java = make_gradle_project('status-untrusted', '8.3', 17)
local untrusted_buf = make_java_buffer(untrusted_java)
local callback_marker = vim.fs.joinpath(tmp, 'status-resolver-called')
local untrusted_cfg = config.resolve({
  profile = 'full',
  launcher = '/bin/sh',
  auto_install = false,
  progress = false,
  jdk_home = jdk21,
  jdk = { scan_system = false, toolchains = false },
  gradle_jdk = function()
    write_file(callback_marker, { 'called' })
    return jdk17
  end,
})
activation.save_trust({ projects = {} })
activation.set_trust(untrusted_root, false)
local untrusted_info = status.collect({ bufnr = untrusted_buf, cfg = untrusted_cfg })
check('status untrusted gradle jdk unknown', untrusted_info.gradle_jdk.state, 'unknown')
check(
  'status untrusted gradle jdk reason',
  untrusted_info.gradle_jdk.label:find('project not trusted', 1, true) ~= nil,
  true
)
check('status untrusted does not invoke gradle_jdk callback', vim.fn.filereadable(callback_marker), 0)

-- Status show notification path and interactive UI actions -------------------
local saved_commands_restart = commands.restart
local saved_commands_reload = commands.reload
local saved_commands_logs = commands.logs
local action_calls = { restart = 0, reload = 0, logs = 0 }
commands.restart = function()
  action_calls.restart = action_calls.restart + 1
end
commands.reload = function()
  action_calls.reload = action_calls.reload + 1
end
commands.logs = function()
  action_calls.logs = action_calls.logs + 1
end

vim.api.nvim_set_current_buf(gradle_buf)
fake_initialized = { netbeans_client }
notifications = {}
local shown_info, shown_text, shown_buf, shown_win = status.show({ bufnr = gradle_buf })
check('status.show headless returns info', type(shown_info), 'table')
check('status.show headless returns text', type(shown_text), 'string')
check('status.show headless does not open window', shown_win, nil)
check('status.show headless notifies text', last_notification_contains('NetBeans Java'), true)
check('status.show notification includes actions', last_notification_contains('[r] Restart'), true)

local ui_info, ui_text, ui_buf, ui_win = status.show({ bufnr = gradle_buf, ui = true })
check('status.show ui returns info', type(ui_info), 'table')
check('status.show ui returns text', type(ui_text), 'string')
check('status.show ui opens window', type(ui_win), 'number')
check('status.show ui window valid', ui_win and vim.api.nvim_win_is_valid(ui_win), true)
check('status.show ui buffer filetype', ui_buf and vim.bo[ui_buf].filetype, 'netbeans-lsp.nvim-status')
check('status.show ui buffer nomodifiable', ui_buf and vim.bo[ui_buf].modifiable, false)
local status_lines = ui_buf and vim.api.nvim_buf_get_lines(ui_buf, 0, -1, false) or {}
check('status.show ui buffer has action row', table.concat(status_lines, '\n'):find('[r] Restart', 1, true) ~= nil, true)

local function status_mapping(bufnr, lhs)
  for _, entry in ipairs(vim.api.nvim_buf_get_keymap(bufnr, 'n')) do
    if entry.lhs == lhs then
      return entry
    end
  end
  return nil
end
local function invoke_status_action(lhs)
  -- Reopen the UI each time because each action closes the status window.
  local _, _, buf, win = status.show({ bufnr = gradle_buf, ui = true })
  check('status action reopened window ' .. lhs, type(win), 'number')
  local map = buf and status_mapping(buf, lhs)
  check('status action mapping exists ' .. lhs, type(map) == 'table', true)
  if map and map.callback then
    map.callback()
  end
end
invoke_status_action('r')
check('status action r restarts', action_calls.restart, 1)
invoke_status_action('l')
check('status action l opens logs', action_calls.logs, 1)
invoke_status_action('i')
check('status action i reimports', action_calls.reload, 1)
invoke_status_action('q')
check('status action q closes window', #vim.api.nvim_list_wins() >= 1, true)

commands.restart = saved_commands_restart
commands.reload = saved_commands_reload
commands.logs = saved_commands_logs

-- Status server error/setup error rendering.
local saved_setup_error = plugin.config.setup_error
plugin.config.setup_error = 'bundle missing'
local error_info = status.collect({ bufnr = gradle_buf })
check('status setup error changes server label', error_info.server.label, 'Error')
local error_text = status.render(error_info)
check('status render includes setup error row', error_text:find('Setup error', 1, true) ~= nil, true)
plugin.config.setup_error = saved_setup_error

-- Log viewing -----------------------------------------------------------------
local session = state.attach_client({
  id = 9101,
  config = { root_dir = gradle_root },
})
write_file(session.messages_log, { 'line one', 'line two', 'Indexing completed.' })
write_file(session.output_log, { '[INFO] build output line' })
write_file(session.stderr_log, { 'stderr line' })
local log_paths = status.log_paths({ bufnr = gradle_buf })
check('status log paths found', type(log_paths), 'table')
check('status log messages path', log_paths and log_paths.messages, session.messages_log)
check('status log output path', log_paths and log_paths.output, session.output_log)

notifications = {}
local opened_messages, opened_path = status.open_logs('messages', { bufnr = gradle_buf, ui = true })
check('open_logs messages succeeds', opened_messages, true)
check('open_logs messages path', opened_path, session.messages_log)
local log_buf = vim.api.nvim_get_current_buf()
local log_lines = table.concat(vim.api.nvim_buf_get_lines(log_buf, 0, -1, false), '\n')
check('open_logs viewer includes header path', log_lines:find(session.messages_log, 1, true) ~= nil, true)
check('open_logs viewer includes log contents', log_lines:find('Indexing completed.', 1, true) ~= nil, true)
check('open_logs viewer nomodifiable', vim.bo[log_buf].modifiable, false)
local log_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_close(log_win, true)

local headless_log_ok, headless_log_path = status.open_logs('output', { bufnr = gradle_buf })
check('open_logs headless succeeds', headless_log_ok, true)
check('open_logs headless path', headless_log_path, session.output_log)
check('open_logs headless notifies sample', last_notification_contains('build output line'), true)

notifications = {}
local invalid_log_ok = status.open_logs('bogus', { bufnr = gradle_buf })
check('open_logs rejects invalid kind', invalid_log_ok, false)
check('open_logs invalid kind notifies', last_notification_contains('unknown log'), true)

local command_log_opened = commands.logs('messages', { bufnr = gradle_buf, ui = true })
check('commands.logs forwards kind/opts', command_log_opened, true)
local command_log_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_close(command_log_win, true)

vim.fn.delete(session.messages_log)
notifications = {}
local missing_log_ok, missing_log_path = status.open_logs('messages', { bufnr = gradle_buf })
check('open_logs missing file returns false', missing_log_ok, false)
check('open_logs missing file path', missing_log_path, session.messages_log)
check('open_logs missing file notifies', last_notification_contains('not available yet'), true)

-- Project history ordering across same-second/same-process sessions ----------
do
local history_root, history_java = make_gradle_project('status-history', '8.3', 17)
local history_buf = make_java_buffer(history_java)
local history_sessions_dir = vim.fs.joinpath(state.base(), 'sessions')
vim.fn.mkdir(history_sessions_dir, 'p')
local history_tag = state.root_tag(history_root)
local function make_history_session(sequence, text)
  local dir = vim.fs.joinpath(history_sessions_dir, ('%s-%d-%d'):format(history_tag, 4321, sequence))
  local messages = vim.fs.joinpath(dir, 'userdir', 'var', 'log', 'messages.log')
  write_file(messages, { text })
  return dir, messages
end
local history_dir9, history_msg9 = make_history_session(9, 'history sequence 9')
local history_dir10, history_msg10 = make_history_session(10, 'history sequence 10')
local function set_session_mtime(path, sec, nsec)
  local stamp = sec + (nsec or 0) / 1000000000
  assert(vim.uv.fs_utime(path, stamp, stamp))
end
set_session_mtime(history_dir9, 1700000000, 500000000)
set_session_mtime(history_dir10, 1700000000, 500000000)
local history_recent = state.recent_sessions(1, history_root)
check('same-time same-process history picks numeric sequence 10 over 9', history_recent[1], history_dir10)
local history_logs = status.log_paths({ bufnr = history_buf })
check('latest log lookup uses sequence 10 over 9', history_logs and history_logs.messages, history_msg10)

-- Newer nanosecond timestamp wins even when its sequence number is lower.
set_session_mtime(history_dir9, 1700000000, 700000000)
set_session_mtime(history_dir10, 1700000000, 500000000)
local history_recent_ns = state.recent_sessions(1, history_root)
check('history ordering compares full mtime nanoseconds', history_recent_ns[1], history_dir9)
local history_logs_ns = status.log_paths({ bufnr = history_buf })
check('latest log lookup honors newer nanosecond timestamp', history_logs_ns and history_logs_ns.messages, history_msg9)

-- Equal-time order must be transitive across projects/PIDs and input order.
local order_a = vim.fs.joinpath(tmp, 'order-a')
local order_z = vim.fs.joinpath(tmp, 'order-z')
local order_m = vim.fs.joinpath(tmp, 'order-m')
local order_entries = {
  { root = order_a, pid = 1, seq = 10 },
  { root = order_z, pid = 1, seq = 9 },
  { root = order_m, pid = 2, seq = 5 },
}
local function order_session_path(entry)
  return vim.fs.joinpath(
    history_sessions_dir,
    ('%s-%d-%d'):format(state.root_tag(entry.root), entry.pid, entry.seq)
  )
end
local expected_order = {
  order_session_path(order_entries[3]),
  order_session_path(order_entries[1]),
  order_session_path(order_entries[2]),
}
local order_permutations = {
  { 1, 2, 3 },
  { 3, 2, 1 },
  { 2, 3, 1 },
  { 2, 1, 3 },
}
for _, permutation in ipairs(order_permutations) do
  for _, entry in ipairs(order_entries) do
    vim.fn.delete(order_session_path(entry), 'rf')
  end
  for _, index in ipairs(permutation) do
    local entry = order_entries[index]
    local path = order_session_path(entry)
    vim.fn.mkdir(path, 'p')
    write_file(vim.fs.joinpath(path, 'marker'), { 'order' })
    set_session_mtime(path, 2000000000, 0)
  end
  local ordered = state.recent_sessions(3)
  check(
    'cross-project equal-time order ' .. table.concat(permutation, ','),
    vim.inspect(ordered),
    vim.inspect(expected_order)
  )
end
for _, entry in ipairs(order_entries) do
  vim.fn.delete(order_session_path(entry), 'rf')
end
end

-- Running rows use the active session, not refreshed next-launch config -------
local function attach_session_for_client(client, root, metadata)
  local session = state.session_paths(root)
  for key, value in pairs(metadata or {}) do
    session[key] = value
  end
  client.config._netbeans_lsp_session = session
  state.attach_client(client)
  return session
end

do
local metadata_root, metadata_java = make_gradle_project('status-metadata', '8.3', 17)
activation.set_trust(metadata_root, true)
local metadata_buf = make_java_buffer(metadata_java)
local metadata_client = make_client(9110, 'netbeans', metadata_root)
local metadata_session = attach_session_for_client(metadata_client, metadata_root, {
  launcher_version = '32.0.1',
  jdk_home = jdk17,
  jdk_info = { vendor = 'Temurin', major = 17, version = '17.0.16' },
  jdk_source = 'explicit',
  gradle = {
    effective = 'gradle_jdk',
    home = jdk17,
    info = { vendor = 'Temurin', major = 17, version = '17.0.16' },
    source = 'gradle_jdk',
  },
})
fake_initialized = { metadata_client }
fake_pending_netbeans = {}
fake_buf_clients = { [metadata_buf] = { metadata_client } }
local saved_plugin_config = {
  launcher_version = plugin.config.launcher_version,
  jdk_home = plugin.config.jdk_home,
  jdk_info = plugin.config.jdk_info,
  jdk_source = plugin.config.jdk_source,
  gradle_jdk = plugin.config.options.gradle_jdk,
}
plugin.config.launcher_version = '33.0.0'
plugin.config.jdk_home = jdk21
plugin.config.jdk_info = { vendor = 'Temurin', major = 21, version = '21.0.9' }
plugin.config.jdk_source = 'explicit'
plugin.config.options.gradle_jdk = jdk21

local metadata_info = status.collect({ bufnr = metadata_buf })
check('active status version comes from session', metadata_info.version, '32.0.1')
check('active status server JDK comes from session', metadata_info.server_jdk.label, 'Temurin 17')
check('active status server JDK home comes from session', metadata_info.server_jdk.home, jdk17)
check('active status server JDK next_launch flag', metadata_info.server_jdk.next_launch, false)
check('active status Gradle JDK comes from session', metadata_info.gradle_jdk.label, 'Temurin 17')
check('active status Gradle JDK home comes from session', metadata_info.gradle_jdk.home, jdk17)

metadata_session.gradle = { effective = 'server' }
local live_server_gradle = status.collect({ bufnr = metadata_buf })
check('active Gradle server-effective runtime uses session JDK', live_server_gradle.gradle_jdk.label, 'Temurin 17')

metadata_session.gradle = { error = 'live Gradle runtime error', requested_major = 17 }
local live_error_gradle = status.collect({ bufnr = metadata_buf })
check('active Gradle runtime error state', live_error_gradle.gradle_jdk.state, 'error')
check(
  'active Gradle runtime error text',
  live_error_gradle.gradle_jdk.label:find('live Gradle runtime error', 1, true) ~= nil,
  true
)
check('active Gradle runtime error major', live_error_gradle.gradle_jdk.requested_major, 17)

local stopped_metadata_buf = make_java_buffer(vim.fs.joinpath(metadata_root, 'src', 'main', 'java', 'Other.java'))
fake_initialized = {}
fake_buf_clients = { [stopped_metadata_buf] = {} }
local next_launch_info = status.collect({ bufnr = stopped_metadata_buf })
check('stopped status version uses next-launch config', next_launch_info.version, '33.0.0')
check('stopped status server JDK uses next-launch config', next_launch_info.server_jdk.label, 'Temurin 21')
check('stopped status next_launch flag', next_launch_info.server_jdk.next_launch, true)
check('stopped status Gradle JDK uses next-launch resolver', next_launch_info.gradle_jdk.label, 'Temurin 21')

local bare_root, bare_java = make_gradle_project('status-bare-session', '8.3', 17)
activation.set_trust(bare_root, true)
local bare_buf = make_java_buffer(bare_java)
local bare_client = make_client(9111, 'netbeans', bare_root)
local live_gradle_marker = vim.fs.joinpath(tmp, 'status-live-gradle-resolver-called')
attach_session_for_client(bare_client, bare_root, {})
fake_initialized = { bare_client }
fake_buf_clients = { [bare_buf] = { bare_client } }
plugin.config.options.gradle_jdk = function()
  write_file(live_gradle_marker, { 'called' })
  return jdk21
end
local bare_info = status.collect({ bufnr = bare_buf })
check('active session without launcher metadata stays unknown', bare_info.version, 'unknown')
check('active session without JDK metadata stays unknown', bare_info.server_jdk.label, 'unknown')
check('active session without Gradle metadata stays unknown', bare_info.gradle_jdk.label, 'unknown')
check(
  'active session without Gradle metadata avoids fresh resolver',
  vim.fn.filereadable(live_gradle_marker),
  0
)

-- Partial live Gradle metadata must render from captured fields only and
-- never probe a project-local JDK, especially after trust is revoked.
local partial_root, partial_java = make_gradle_project('status-partial-gradle', '8.3', 17)
local partial_probe_home = touch_dir(vim.fs.joinpath(tmp, 'status-partial-probe-jdk'))
local partial_probe_marker = vim.fs.joinpath(tmp, 'status-partial-probe-called')
write_executable(vim.fs.joinpath(partial_probe_home, 'bin', 'java'), {
  '#!/bin/sh',
  'echo probed > "' .. partial_probe_marker .. '"',
  'echo \'openjdk version "17.0.5"\' >&2',
  'exit 0',
})
local partial_buf = make_java_buffer(partial_java)
local partial_client = make_client(9112, 'netbeans', partial_root)
local partial_session = attach_session_for_client(partial_client, partial_root, {
  launcher_version = '32.0.1',
  jdk_home = jdk17,
  jdk_info = { vendor = 'Temurin', major = 17, version = '17.0.16' },
  gradle = {
    effective = 'gradle_jdk',
    home = partial_probe_home,
    jdk_home = partial_probe_home,
  },
})
fake_initialized = { partial_client }
fake_buf_clients = { [partial_buf] = { partial_client } }
activation.set_trust(partial_root, true)
local partial_path_info = status.collect({ bufnr = partial_buf })
check('partial live Gradle metadata shows captured path', partial_path_info.gradle_jdk.label, partial_probe_home)
check('partial live Gradle path render does not probe', vim.fn.filereadable(partial_probe_marker), 0)

partial_session.gradle = {
  effective = 'gradle_jdk',
  home = partial_probe_home,
  jdk_home = partial_probe_home,
  vendor = 'Temurin',
  major = 17,
}
local partial_vendor_info = status.collect({ bufnr = partial_buf })
check('partial live Gradle metadata shows captured vendor/major', partial_vendor_info.gradle_jdk.label, 'Temurin 17')
check('partial live Gradle vendor/major render does not probe', vim.fn.filereadable(partial_probe_marker), 0)

partial_session.gradle = {
  effective = 'gradle_jdk',
  home = partial_probe_home,
  jdk_home = partial_probe_home,
  version = '17.0.5',
}
local partial_version_info = status.collect({ bufnr = partial_buf })
check('partial live Gradle metadata shows captured version', partial_version_info.gradle_jdk.label, '17.0.5')
check('partial live Gradle version render does not probe', vim.fn.filereadable(partial_probe_marker), 0)

activation.set_trust(partial_root, false)
local partial_untrusted_info = status.collect({ bufnr = partial_buf })
check('denied trust active Gradle status state', partial_untrusted_info.gradle_jdk.state, 'unknown')
check('denied trust active Gradle status label', partial_untrusted_info.gradle_jdk.label, 'unknown (project not trusted)')
check('denied trust active Gradle status does not probe', vim.fn.filereadable(partial_probe_marker), 0)
state.detach_client(9112)

plugin.config.launcher_version = saved_plugin_config.launcher_version
plugin.config.jdk_home = saved_plugin_config.jdk_home
plugin.config.jdk_info = saved_plugin_config.jdk_info
plugin.config.jdk_source = saved_plugin_config.jdk_source
plugin.config.options.gradle_jdk = saved_plugin_config.gradle_jdk
state.detach_client(9110)
state.detach_client(9111)
end

-- Native root overrides, pending launches, and project-scoped logs ------------
do
local native_nested_root, native_java = make_gradle_project('status-native-ws/app', '8.3', 17)
local native_root = vim.fs.joinpath(tmp, 'status-native-ws')
activation.set_trust(native_root, true)
activation.set_trust(native_nested_root, true)
local native_buf = make_java_buffer(native_java)
local native_client = make_client(9120, 'netbeans', native_root)
local native_session = attach_session_for_client(native_client, native_root, {
  launcher_version = '32.0.1',
  jdk_home = jdk17,
  jdk_info = { vendor = 'Temurin', major = 17, version = '17.0.16' },
})
write_file(native_session.messages_log, { 'native project log' })
fake_initialized = { native_client }
fake_pending_netbeans = {}
fake_buf_clients = { [native_buf] = { native_client } }

local native_info = status.collect({ bufnr = native_buf })
check('native root override status running', native_info.server.state, 'running')
check('native root override status label', native_info.server.label, 'Running')
check('native root override project root is client root', native_info.project.root, native_root)
check('native root override build root stays discovered', native_info.project.build_root, native_nested_root)
check('native root override build system', native_info.build_system.kind, 'gradle')
check('native root override client count', native_info.server.clients, 1)
check('native root override pending count', native_info.server.pending, 0)
local native_logs = status.log_paths({ bufnr = native_buf })
check('native root override logs from client session', native_logs and native_logs.messages, native_session.messages_log)

local pending_root, pending_java = make_gradle_project('status-pending', '8.3', 17)
activation.set_trust(pending_root, true)
local pending_buf = make_java_buffer(pending_java)
local pending_client = make_client(9121, 'netbeans', pending_root, { initialized = false })
local pending_session = state.session_paths(pending_root)
pending_session.launcher_version = '32.0.1'
pending_session.jdk_home = jdk17
pending_session.jdk_info = { vendor = 'Temurin', major = 17, version = '17.0.16' }
pending_session.gradle = {
  effective = 'gradle_jdk',
  home = jdk21,
  info = { vendor = 'Temurin', major = 21, version = '21.0.9' },
  source = 'gradle_jdk',
}
pending_client.config._netbeans_lsp_session = pending_session
write_file(pending_session.messages_log, { 'pending project log' })
fake_initialized = {}
fake_pending_netbeans = { pending_client }
fake_buf_clients = { [pending_buf] = { pending_client } }

local pending_info = status.collect({ bufnr = pending_buf })
check('pending matching client status starting', pending_info.server.state, 'starting')
check('pending matching client status label', pending_info.server.label, 'Starting')
check('pending matching client pending count', pending_info.server.pending, 1)
check('pending matching client initialized count', pending_info.server.clients, 0)
check('pending matching client version from session', pending_info.version, '32.0.1')
check('pending matching client JDK from session', pending_info.server_jdk.label, 'Temurin 17')
check('pending matching Gradle JDK from session', pending_info.gradle_jdk.label, 'Temurin 21')
check('pending matching indexing unknown starting', pending_info.indexing.label, 'unknown (starting)')
local pending_logs = status.log_paths({ bufnr = pending_buf })
check('pending matching logs use pending session', pending_logs and pending_logs.messages, pending_session.messages_log)

-- Root-matched initializing clients are also detected without an attach entry.
fake_buf_clients[pending_buf] = {}
local pending_by_root = status.collect({ bufnr = pending_buf })
check('root-matched pending client status starting', pending_by_root.server.state, 'starting')
check('root-matched pending client pending count', pending_by_root.server.pending, 1)
check('root-matched pending client initialized count', pending_by_root.server.clients, 0)
fake_buf_clients[pending_buf] = { pending_client }

-- A stopped project must not borrow another project's active log.
local other_root, other_java = make_gradle_project('status-other', '8.3', 17)
activation.set_trust(other_root, true)
local other_buf = make_java_buffer(other_java)
fake_initialized = { native_client }
fake_pending_netbeans = {}
fake_buf_clients = { [native_buf] = { native_client }, [other_buf] = {} }
check('stopped project without session has no logs', status.log_paths({ bufnr = other_buf }), nil)
notifications = {}
local missing_open, missing_path = commands.logs(nil, { bufnr = other_buf, ui = false })
check('NbLogs stopped project without session returns false', missing_open, false)
check('NbLogs stopped project without session has no path', missing_path, nil)
check('NbLogs stopped project reports no logs', last_notification_contains('no NetBeans session logs found yet'), true)
check('NbLogs stopped project excludes other active log', last_notification_contains('native project log'), false)

-- Simultaneous active projects select their own sessions.
local other_client = make_client(9122, 'netbeans', other_root)
local other_session = attach_session_for_client(other_client, other_root, {
  launcher_version = '32.0.1',
  jdk_home = jdk17,
  jdk_info = { vendor = 'Temurin', major = 17, version = '17.0.16' },
})
write_file(other_session.messages_log, { 'other project log' })
fake_initialized = { native_client, other_client }
fake_buf_clients = { [native_buf] = { native_client }, [other_buf] = { other_client } }
local simultaneous_a = status.log_paths({ bufnr = native_buf })
local simultaneous_b = status.log_paths({ bufnr = other_buf })
check('simultaneous project A logs', simultaneous_a and simultaneous_a.messages, native_session.messages_log)
check('simultaneous project B logs', simultaneous_b and simultaneous_b.messages, other_session.messages_log)

-- After detaching B's client, B still finds its own historical session only.
state.detach_client(9122)
fake_initialized = { native_client }
fake_buf_clients = { [native_buf] = { native_client }, [other_buf] = {} }
local historical_b = status.log_paths({ bufnr = other_buf })
check('stopped project uses own project history log', historical_b and historical_b.messages, other_session.messages_log)
check('stopped project history is not other session', historical_b and historical_b.messages ~= native_session.messages_log, true)
notifications = {}
local history_opened, history_path = commands.logs(nil, { bufnr = other_buf, ui = false })
check('NbLogs stopped project opens its project history', history_opened, true)
check('NbLogs stopped project path', history_path, other_session.messages_log)
check('NbLogs stopped project emits its own log sample', last_notification_contains('other project log'), true)
check('NbLogs stopped project excludes active project log', last_notification_contains('native project log'), false)
end

-- Real panel actions target the displayed native root/session, not every project.
do
local action_nested_root, action_java = make_gradle_project('status-action-ws/app', '8.3', 17)
local action_root = vim.fs.joinpath(tmp, 'status-action-ws')
activation.set_trust(action_root, true)
activation.set_trust(action_nested_root, true)
local action_buf = make_java_buffer(action_java)
local action_other_root, action_other_java = make_gradle_project('status-action-other', '8.3', 17)
activation.set_trust(action_other_root, true)
local action_other_buf = make_java_buffer(action_other_java)
local action_client = make_client(9130, 'netbeans', action_root)
local action_other_client = make_client(9131, 'netbeans', action_other_root)
local action_session = attach_session_for_client(action_client, action_root, {
  launcher_version = '32.0.1',
  jdk_home = jdk17,
  jdk_info = { vendor = 'Temurin', major = 17, version = '17.0.16' },
})
local action_other_session = attach_session_for_client(action_other_client, action_other_root, {
  launcher_version = '32.0.1',
  jdk_home = jdk17,
  jdk_info = { vendor = 'Temurin', major = 17, version = '17.0.16' },
})
write_file(action_session.messages_log, { 'action project log' })
write_file(action_other_session.messages_log, { 'other action project log' })
fake_initialized = { action_client, action_other_client }
fake_pending_netbeans = {}
fake_buf_clients = {
  [action_buf] = { action_client },
  [action_other_buf] = { action_other_client },
}

local saved_index_clear = index.clear
local saved_start_project = plugin._start_project_after_preflight
local cleared_roots = {}
local started_roots = {}
index.clear = function(root)
  cleared_roots[#cleared_roots + 1] = root
  return true, { cleared = true }
end
plugin._start_project_after_preflight = function(root, cfg, done)
  local _cfg, _done = cfg, done
  started_roots[#started_roots + 1] = root
  return 'pending'
end

local main_win = vim.api.nvim_get_current_win()
local panel_info, _, panel_buf, panel_win = status.show({ bufnr = action_buf, ui = true })
check('action panel shows native root', panel_info.project.root, action_root)
check('action panel opens', type(panel_win), 'number')

-- Switch the regular window to the other project before invoking Logs.
vim.api.nvim_set_current_win(main_win)
vim.api.nvim_win_set_buf(main_win, action_other_buf)
notifications = {}
local logs_map = panel_buf and status_mapping(panel_buf, 'l')
check('real panel logs mapping exists', type(logs_map) == 'table', true)
if logs_map and logs_map.callback then
  logs_map.callback()
end
check('panel logs use displayed project session', last_notification_contains(action_session.messages_log), true)
check('panel logs exclude current-window other session', last_notification_contains(action_other_session.messages_log), false)

vim.api.nvim_set_current_win(main_win)
local _, _, panel_buf2 = status.show({ bufnr = action_buf, ui = true })
notifications = {}
local reload_map = panel_buf2 and status_mapping(panel_buf2, 'i')
check('real panel reimport mapping exists', type(reload_map) == 'table', true)
if reload_map and reload_map.callback then
  reload_map.callback()
end
check('panel reimport clears only displayed root', vim.inspect(cleared_roots), vim.inspect({ action_root }))
check('panel reimport starts only displayed root', vim.inspect(started_roots), vim.inspect({ action_root }))
check('panel reimport stopped displayed client', action_client._stop_calls, 1)
check('panel reimport left other client untouched', action_other_client._stop_calls, 0)
check('panel reimport left other client running', action_other_client._stopped, false)
check('panel reimport reports no error', last_notification_contains('status action failed'), false)

-- Refreshing from inside the panel preserves its subject; external/explicit
-- invocations still retarget it.
local saved_cwd = vim.uv.cwd()
action_client._stopped = false
action_client._stop_calls = 0
vim.api.nvim_set_current_win(main_win)
vim.api.nvim_win_set_buf(main_win, action_buf)
assert(vim.uv.chdir(action_other_root))
local subject_info, _, subject_panel_buf, subject_panel_win = status.show({ bufnr = action_buf, ui = true })
check('refresh panel subject project', subject_info.project.root, action_root)
check('refresh panel float is focused', vim.api.nvim_get_current_buf(), subject_panel_buf)
local repeat_cwd_info = commands.status({ ui = true })
check('repeat status inside panel preserves project', repeat_cwd_info.project.root, action_root)
check('repeat status inside panel reuses buffer', vim.fn.bufnr('netbeans-lsp.nvim://status'), subject_panel_buf)
check('repeat status inside panel reuses window', vim.api.nvim_win_is_valid(subject_panel_win), true)
check('repeat status inside panel stays focused', vim.api.nvim_get_current_buf(), subject_panel_buf)
cleared_roots = {}
started_roots = {}
local repeat_reload_map = status_mapping(subject_panel_buf, 'i')
check('repeat panel reimport mapping exists', type(repeat_reload_map) == 'table', true)
if repeat_reload_map and repeat_reload_map.callback then
  repeat_reload_map.callback()
end
check('repeat panel reimport keeps displayed root', vim.inspect(cleared_roots), vim.inspect({ action_root }))
check('repeat panel reimport starts displayed root', vim.inspect(started_roots), vim.inspect({ action_root }))

action_client._stopped = false
action_client._stop_calls = 0
vim.api.nvim_set_current_win(main_win)
vim.api.nvim_win_set_buf(main_win, action_buf)
local _, _, reopened_panel_buf, _ = status.show({ bufnr = action_buf, ui = true })
local repeat_cwd_info2 = commands.status({ ui = true })
check('repeat status after reimport preserves project', repeat_cwd_info2.project.root, action_root)
notifications = {}
local repeat_log_map = status_mapping(reopened_panel_buf, 'l')
check('repeat panel logs mapping exists', type(repeat_log_map) == 'table', true)
if repeat_log_map and repeat_log_map.callback then
  repeat_log_map.callback()
end
check('repeat panel logs preserve displayed session', last_notification_contains(action_session.messages_log), true)
check('repeat panel logs exclude cwd project session', last_notification_contains(action_other_session.messages_log), false)

-- External :NbStatus invocation from a different buffer retargets the panel.
vim.api.nvim_set_current_win(main_win)
vim.api.nvim_win_set_buf(main_win, action_buf)
local _, _, switch_panel_buf = status.show({ bufnr = action_buf, ui = true })
vim.api.nvim_set_current_win(main_win)
vim.api.nvim_win_set_buf(main_win, action_other_buf)
local external_info = commands.status({ ui = true })
check('external status from other buffer switches project', external_info.project.root, action_other_root)
notifications = {}
local external_log_map = status_mapping(switch_panel_buf, 'l')
check('external panel logs mapping exists', type(external_log_map) == 'table', true)
if external_log_map and external_log_map.callback then
  external_log_map.callback()
end
check('external panel logs target other project session', last_notification_contains(action_other_session.messages_log), true)
check('external panel logs exclude prior project session', last_notification_contains(action_session.messages_log), false)

-- Explicit opts.bufnr overrides the panel subject even when invoked from inside it.
vim.api.nvim_set_current_win(main_win)
vim.api.nvim_win_set_buf(main_win, action_other_buf)
local other_subject_info, _, other_subject_buf = status.show({ bufnr = action_other_buf, ui = true })
check('explicit test opens panel on other project', other_subject_info.project.root, action_other_root)
local explicit_info = commands.status({ bufnr = action_buf, ui = true })
check('explicit bufnr overrides panel subject', explicit_info.project.root, action_root)
notifications = {}
local explicit_log_map = status_mapping(other_subject_buf, 'l')
check('explicit override logs mapping exists', type(explicit_log_map) == 'table', true)
if explicit_log_map and explicit_log_map.callback then
  explicit_log_map.callback()
end
check('explicit override target logs displayed project session', last_notification_contains(action_session.messages_log), true)
check('explicit override target excludes previous project session', last_notification_contains(action_other_session.messages_log), false)
check('refresh test panel closed after action', vim.api.nvim_buf_is_valid(other_subject_buf), false)
assert(vim.uv.chdir(saved_cwd))

-- :NbReload CLI without a target keeps reloading all active projects.
action_client._stopped = false
action_client._stop_calls = 0
cleared_roots = {}
started_roots = {}
local cli_ok = commands.reload({ args = '', bang = false })
check('NbReload CLI reload succeeds', cli_ok, true)
local cleared_sorted = vim.deepcopy(cleared_roots)
local started_sorted = vim.deepcopy(started_roots)
table.sort(cleared_sorted)
table.sort(started_sorted)
local expected_sorted = { action_root, action_other_root }
table.sort(expected_sorted)
check('NbReload CLI clears all active project caches', vim.inspect(cleared_sorted), vim.inspect(expected_sorted))
check('NbReload CLI starts all active project roots', vim.inspect(started_sorted), vim.inspect(expected_sorted))

index.clear = saved_index_clear
plugin._start_project_after_preflight = saved_start_project
state.detach_client(9120)
state.detach_client(9121)
state.detach_client(9130)
state.detach_client(9131)
fake_initialized = {}
fake_pending_netbeans = {}
fake_buf_clients = {}
end

-- Conflict detection ----------------------------------------------------------
local conflict_root, conflict_java = make_gradle_project('status-conflicts', '8.3', 17)
local conflict_buf = make_java_buffer(conflict_java)
vim.api.nvim_set_current_buf(conflict_buf)
local nb_client = make_client(9201, 'netbeans', conflict_root)
local jdt_client = make_client(9202, 'jdtls', conflict_root)
fake_buf_clients[conflict_buf] = { nb_client, jdt_client }

check('conflicts identifies jdtls', conflicts.is_other_java_language_server(jdt_client), true)
check('conflicts ignores netbeans', conflicts.is_other_java_language_server(nb_client), false)
check(
  'conflicts identifies eclipse.jdt.ls',
  conflicts.is_other_java_language_server(make_client(1, 'eclipse.jdt.ls', conflict_root)),
  true
)
check(
  'conflicts identifies java-language-server',
  conflicts.is_other_java_language_server(make_client(2, 'java-language-server', conflict_root)),
  true
)
check(
  'conflicts identifies jdtls command',
  conflicts.is_other_java_language_server(make_client(3, 'custom', conflict_root, { cmd = { 'jdtls' } })),
  true
)
check(
  'conflicts ignores unrelated server',
  conflicts.is_other_java_language_server(make_client(4, 'unrelated-lsp', conflict_root)),
  false
)
check(
  'conflicts ignores stopped server',
  conflicts.is_other_java_language_server(make_client(5, 'jdtls', conflict_root, { stopped = true })),
  false
)
check('conflicts conflict_names', vim.inspect(conflicts.conflict_names(conflict_buf)), vim.inspect({ 'jdtls' }))
check('conflicts has_conflict', conflicts.has_conflict(conflict_buf), true)

conflicts.setup({ conflict_warning = true })
local attach_autocmds = vim.api.nvim_get_autocmds({ group = 'NetBeansLspConflicts', event = 'LspAttach' })
check('conflict setup registers LspAttach autocmd', #attach_autocmds >= 1, true)
notifications = {}
local found_names = conflicts.check_buffer(conflict_buf, { cfg = { conflict_warning = true } })
check('check_buffer returns conflicts', vim.inspect(found_names), vim.inspect({ 'jdtls' }))
check('check_buffer warns about conflict', last_notification_contains('another Java language server (jdtls)'), true)
check('check_buffer warning mentions duplicates', last_notification_contains('duplicate diagnostics'), true)
notifications = {}
conflicts.check_buffer(conflict_buf, { cfg = { conflict_warning = true } })
check('check_buffer deduplicates warning', #notifications, 0)
check('conflict detection does not stop jdtls', jdt_client._stop_calls, 0)
check('conflict detection leaves jdtls running', jdt_client._stopped, false)

-- Repeated setup and unrelated detaches keep the existing conflict deduplicated.
notifications = {}
conflicts.setup({ conflict_warning = true })
vim.api.nvim_exec_autocmds('LspAttach', { buffer = conflict_buf, data = { buf = conflict_buf, client_id = 9202 } })
vim.api.nvim_exec_autocmds('LspDetach', { buffer = conflict_buf, data = { buf = conflict_buf, client_id = 9999 } })
vim.wait(150)
check('repeated setup keeps conflict warning deduplicated', last_notification_contains('another Java language server'), false)
check('unrelated detach does not duplicate conflict warning', last_notification_contains('another Java language server'), false)

-- Once the conflict is resolved, a new attach warns again.
fake_buf_clients[conflict_buf] = { nb_client }
check(
  'resolved conflict clears dedup state',
  vim.inspect(conflicts.check_buffer(conflict_buf, { cfg = { conflict_warning = true } })),
  vim.inspect({})
)
fake_buf_clients[conflict_buf] = { nb_client, jdt_client }
notifications = {}
vim.api.nvim_exec_autocmds('LspAttach', { buffer = conflict_buf, data = { buf = conflict_buf, client_id = 9202 } })
local new_conflict_warned = vim.wait(150, function()
  return last_notification_contains('another Java language server')
end, 10)
check('LspAttach autocmd emits warning for new conflict', new_conflict_warned, true)
check('LspAttach warning names conflicting server', last_notification_contains('another Java language server (jdtls)'), true)

-- Only one server, non-Java buffer, or stopped server does not warn.
fake_buf_clients[conflict_buf] = { nb_client }
conflicts.setup({ conflict_warning = true })
notifications = {}
check('no conflict without other server', vim.inspect(conflicts.check_buffer(conflict_buf, { cfg = { conflict_warning = true } })), vim.inspect({}))
check('no warning without other server', #notifications, 0)
fake_buf_clients[conflict_buf] = { jdt_client }
check('no conflict without netbeans', vim.inspect(conflicts.conflict_names(conflict_buf)), vim.inspect({}))
local non_java_buf = vim.api.nvim_create_buf(true, false)
vim.bo[non_java_buf].filetype = 'text'
fake_buf_clients[non_java_buf] = { nb_client, jdt_client }
check('non-java buffer has no conflict', vim.inspect(conflicts.conflict_names(non_java_buf)), vim.inspect({}))
vim.api.nvim_buf_delete(non_java_buf, { force = true })

-- conflict_warning = false disables autocmds and warnings.
conflicts.setup({ conflict_warning = false })
local ok_disabled_autocmds, disabled_autocmds = pcall(vim.api.nvim_get_autocmds, { group = 'NetBeansLspConflicts' })
check('conflict_warning=false removes autocmds', ok_disabled_autocmds and #disabled_autocmds or 0, 0)
fake_buf_clients[conflict_buf] = { nb_client, jdt_client }
notifications = {}
check(
  'conflict_warning=false suppresses warning',
  vim.inspect(conflicts.check_buffer(conflict_buf, { cfg = { conflict_warning = false } })),
  vim.inspect({})
)
check('conflict_warning=false emits no notification', #notifications, 0)

-- Status surfaces active conflicts.
conflicts.setup({ conflict_warning = true })
local conflict_info = status.collect({ bufnr = conflict_buf })
check('status collects conflicts', vim.inspect(conflict_info.conflicts), vim.inspect({ 'jdtls' }))
local conflict_text = status.render(conflict_info)
check('status render includes conflicts row', conflict_text:find('Conflicts       jdtls attached', 1, true) ~= nil, true)

-- Cleanup.
conflicts.teardown()
local ok_torn_down, torn_down_autocmds = pcall(vim.api.nvim_get_autocmds, { group = 'NetBeansLspConflicts' })
check('conflicts.teardown removes autocmds', ok_torn_down and #torn_down_autocmds or 0, 0)
progress.detach(9101)
state.detach_client(9101)
vim.lsp.get_clients = saved_get_clients
vim.env.HOME = saved_env.HOME
vim.env.JAVA_HOME = saved_env.JAVA_HOME
vim.env.PATH = saved_env.PATH
vim.env.GRADLE_USER_HOME = saved_env.GRADLE_USER_HOME
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME
vim.notify = original_notify
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('STATUS PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d status checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
