--- Real Overseer integration smoke: preserves existing Overseer config,
--- registers the Gradle template provider, discovers tasks on demand, runs a
--- wrapper task with an isolated JAVA_HOME, opens task output, cancels a
--- running task, and enforces the guard component's pre-start trust check.
---
--- Run through tests/package_smoke.sh with NB_LSP_REPO/NB_LSP_OVERSEER_NVIM set.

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

local function write_executable(path, lines)
  write_file(path, lines)
  vim.fn.setfperm(path, 'rwxr-xr-x')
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

local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
root = vim.uv.fs_realpath(root) or root
vim.env.HOME = vim.fs.joinpath(root, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.XDG_DATA_HOME = vim.fs.joinpath(root, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(root, 'cache')
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(root, 'config')
vim.env.GRADLE_HOME = nil
vim.env.PATH = '/usr/bin:/bin:/usr/sbin:/sbin'

vim.opt.rtp:prepend(vim.env.NB_LSP_REPO)
vim.opt.rtp:prepend(vim.env.NB_LSP_OVERSEER_NVIM)
vim.g.mapleader = ' '

local function make_fake_jdk(name, major, version)
  local home = vim.fs.joinpath(root, name)
  write_file(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="' .. version .. '"',
    'IMPLEMENTOR="Temurin"',
  })
  write_executable(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  return home
end

local jdk17 = make_fake_jdk('jdk17', 17, '17.0.16')
local jdk21 = make_fake_jdk('jdk21', 21, '21.0.9')
vim.env.JAVA_HOME = jdk21

local project = vim.fs.joinpath(root, 'project')
write_file(vim.fs.joinpath(project, 'settings.gradle'), { "rootProject.name = 'demo'" })
write_file(vim.fs.joinpath(project, 'build.gradle'), {
  'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }',
})
write_file(vim.fs.joinpath(project, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
  'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
})
local marker = vim.fs.joinpath(root, 'wrapper.log')
local tasks_output = {
  '------------------------------------------------------------',
  "Tasks runnable from root project 'demo'",
  '------------------------------------------------------------',
  '',
  'Build tasks',
  '-----------',
  'build - Assembles and tests this project.',
  'customTask - Runs a custom real Overseer task',
  'clean - Deletes the build directory.',
  '',
  'Verification tasks',
  '------------------',
  'test - Runs the test suite.',
}
local wrapper_lines = {
  '#!/bin/sh',
  "printf 'JAVA_HOME=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$*\" >> '" .. marker .. "'",
  'case "$*" in',
  '  *tasks*)',
  "    cat <<'TASKOUT'",
}
vim.list_extend(wrapper_lines, tasks_output)
vim.list_extend(wrapper_lines, {
  'TASKOUT',
  '    exit 0',
  '    ;;',
  '  *slow*) exec sleep 10 ;;',
  'esac',
  'printf "GRADLE_OUTPUT %s\\n" "$*"',
  'exit 0',
})
write_executable(vim.fs.joinpath(project, 'gradlew'), wrapper_lines)

local overseer = require('overseer')
overseer.setup({
  output = { use_terminal = false, preserve_output = true },
  task_list = { keymaps = { ['<C-t>'] = false } },
})
local config_mod = require('overseer.config')
check('user Overseer output config applied before plugin', config_mod.output.use_terminal, false)
check('user Overseer preserve_output applied', config_mod.output.preserve_output, true)
check('user Overseer task_list keymap removal applied', config_mod.task_list.keymaps['<C-t>'], nil)

local plugin = require('netbeans_lsp')
plugin.setup({
  profile = 'full',
  launcher = '/bin/sh',
  auto_install = false,
  progress = false,
  jdk_home = jdk21,
  gradle_jdk = jdk17,
  jdk = { scan_system = false, toolchains = false },
})
check('setup no error', plugin.config and plugin.config.setup_error, nil)
check('existing Overseer output config preserved', config_mod.output.use_terminal, false)
check('existing Overseer preserve_output preserved', config_mod.output.preserve_output, true)
check('existing Overseer keymap removal preserved', config_mod.task_list.keymaps['<C-t>'], nil)
check('existing Overseer default keymaps preserved', type(config_mod.task_list.keymaps['<CR>']), 'string')

local function mapping(lhs)
  local m = vim.fn.maparg(lhs, 'n', false, true)
  if type(m) ~= 'table' or next(m) == nil then
    return nil
  end
  return m
end
check('Gradle build keymap registered', mapping(' Gb') and mapping(' Gb').desc, 'NetBeans LSP: Gradle build')
check('Gradle picker keymap registered', mapping(' Gg') and mapping(' Gg').desc, 'NetBeans LSP: Gradle task picker')

local activation = require('netbeans_lsp.activation')
local gradle = require('netbeans_lsp.integrations.gradle')
activation.save_trust({ projects = {} })
activation.set_trust(project, true)

local template = require('overseer.template')
local function list_templates(dir)
  local result
  template.list({ dir = dir, filetype = 'java' }, function(tmpls)
    result = tmpls
  end)
  vim.wait(2000, function()
    return result ~= nil
  end, 10)
  return result or {}
end

local listed = list_templates(project)
local names = {}
for _, tmpl in ipairs(listed) do
  names[tmpl.name] = tmpl
end
check('Overseer lists Gradle build template automatically', names['Gradle build'] ~= nil, true)
check('Overseer lists Gradle test template automatically', names['Gradle test'] ~= nil, true)
check('Overseer lists Gradle run template automatically', names['Gradle run'] ~= nil, true)
check('Overseer lists Gradle clean template automatically', names['Gradle clean'] ~= nil, true)
check('discovered custom task absent before discovery', names['Gradle customTask'], nil)

local discovered
local started_discovery = gradle.discover_tasks(project, {
  cfg = plugin.config.options,
  ensure_jdk = false,
}, function(ok, err, tasks)
  discovered = { ok = ok, err = err, tasks = tasks }
end)
check('discovery started', started_discovery, true)
check(
  'discovery completed',
  vim.wait(5000, function()
    return discovered ~= nil
  end, 20),
  true
)
check('discovery succeeded', discovered and discovered.ok, true)
check('discovery no error', discovered and discovered.err, nil)
local discovered_names = {}
for _, task in ipairs(discovered and discovered.tasks or {}) do
  discovered_names[task.name] = true
end
check('discovery finds custom task', discovered_names.customTask, true)

local listed_after = list_templates(project)
local names_after = {}
for _, tmpl in ipairs(listed_after) do
  names_after[tmpl.name] = tmpl
end
check('Overseer lists discovered custom task', names_after['Gradle customTask'] ~= nil, true)
check(
  'discovered template description preserved',
  names_after['Gradle customTask'] and names_after['Gradle customTask'].desc,
  'Runs a custom real Overseer task'
)

-- Run a discovered task through real Overseer jobstart strategy.
local ran
local ran_started = gradle.run_task({ 'customTask' }, {
  project = project,
  cfg = plugin.config.options,
  ensure_jdk = false,
})
check('run_task created real task', type(ran_started), 'table')
ran = ran_started
local ran_success = vim.wait(8000, function()
  return ran and ran:is_complete()
end, 25)
check('real Overseer task completes', ran_success, true)
check('real Overseer task status success', ran and ran.status, overseer.STATUS.SUCCESS)
local marker_text = read_text(marker) or ''
check('wrapper spawned through real Overseer', marker_text:find('ARGS=customTask', 1, true) ~= nil, true)
check('task ran with shared Gradle JDK', marker_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
check('global JAVA_HOME unchanged after real task', vim.env.JAVA_HOME, jdk21)
check('Gradle task output buffer exists', type(ran and ran:get_bufnr()), 'number')
local output_lines = ran and vim.api.nvim_buf_get_lines(ran:get_bufnr(), 0, -1, false) or {}
check(
  'task output buffer contains wrapper output',
  table.concat(output_lines, '\n'):find('GRADLE_OUTPUT customTask', 1, true) ~= nil,
  true
)
check('open_output API succeeds', gradle.open_output(ran, 'horizontal'), true)
check('open_output shows task output in current window', ran and vim.api.nvim_get_current_buf(), ran and ran:get_bufnr())
check('existing user output config still preserved', config_mod.output.use_terminal, false)

-- Cancel a running task and verify its terminal state changes.
local slow_started = gradle.run_task({ 'slow' }, {
  project = project,
  ensure_jdk = false,
})
check('slow task created', type(slow_started), 'table')
local slow_running = vim.wait(4000, function()
  return slow_started and slow_started:is_running()
    and (read_text(marker) or ''):find('ARGS=slow', 1, true) ~= nil
end, 20)
check('slow task is running', slow_running, true)
check('cancel_task succeeds', gradle.cancel_task(slow_started), true)
check('slow task status canceled', slow_started and slow_started.status, overseer.STATUS.CANCELED)

-- Guard component blocks start after trust revocation and allows after restore.
local trust_state = require('netbeans_lsp.activation')
local pending_task
local pending_done = false
require('overseer').run_task({
  name = 'Gradle customTask',
  autostart = false,
  disallow_prompt = true,
  search_params = { dir = project, filetype = 'java' },
}, function(task)
  pending_task = task
  pending_done = true
end)
check(
  'pending template task created',
  vim.wait(3000, function()
    return pending_done
  end, 10),
  true
)
check('pending template task exists', type(pending_task), 'table')
local before_guard_text = read_text(marker) or ''
local before_count = 0
for _ in before_guard_text:gmatch('ARGS=customTask') do
  before_count = before_count + 1
end
trust_state.set_trust(project, false)
local guard_started = pending_task and pending_task:start()
check('guard blocks start after trust revocation', guard_started, false)
vim.wait(150, function()
  return false
end, 20)
local after_guard_text = read_text(marker) or ''
local after_count = 0
for _ in after_guard_text:gmatch('ARGS=customTask') do
  after_count = after_count + 1
end
check('blocked task never spawned wrapper', after_count, before_count)
trust_state.set_trust(project, true)
local re_started = pending_task and pending_task:start()
check('guard allows start after trust restore', re_started, true)
local pending_success = vim.wait(8000, function()
  return pending_task and pending_task:is_complete()
end, 25)
check('restored template task completes', pending_success, true)
check('restored template task status success', pending_task and pending_task.status, overseer.STATUS.SUCCESS)

-- Module wrapper context survives discovery and guard refresh when the
-- reactor wrapper uses a different Gradle version.
local reactor = vim.fs.joinpath(root, 'reactor')
write_file(vim.fs.joinpath(reactor, 'settings.gradle'), { "include 'app'" })
write_file(vim.fs.joinpath(reactor, 'build.gradle'), { '' })
write_file(vim.fs.joinpath(reactor, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
  'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.8-bin.zip',
})
local reactor_marker = vim.fs.joinpath(root, 'reactor-wrapper.log')
write_executable(vim.fs.joinpath(reactor, 'gradlew'), {
  '#!/bin/sh',
  "printf 'JAVA_HOME=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$*\" >> '" .. reactor_marker .. "'",
  'exit 0',
})
local app = vim.fs.joinpath(reactor, 'app')
write_file(vim.fs.joinpath(app, 'build.gradle'), { '' })
write_file(vim.fs.joinpath(app, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
  'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
})
local module_marker = vim.fs.joinpath(root, 'module-wrapper.log')
local module_tasks_output = {
  '------------------------------------------------------------',
  "Tasks runnable from root project 'demo'",
  '------------------------------------------------------------',
  '',
  'Build tasks',
  '-----------',
  'build - Assembles and tests this project.',
  'moduleTask - Runs the module task',
  '',
  'Verification tasks',
  '------------------',
  'test - Runs the test suite.',
}
local module_wrapper_lines = {
  '#!/bin/sh',
  "printf 'JAVA_HOME=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$*\" >> '" .. module_marker .. "'",
  'case "$*" in',
  '  *tasks*)',
  "    cat <<'TASKOUT'",
}
vim.list_extend(module_wrapper_lines, module_tasks_output)
vim.list_extend(module_wrapper_lines, {
  'TASKOUT',
  '    exit 0',
  '    ;;',
  'esac',
  'exit 0',
})
write_executable(vim.fs.joinpath(app, 'gradlew'), module_wrapper_lines)
local module_file = vim.fs.joinpath(app, 'src', 'main', 'java', 'Main.java')
write_file(module_file, { 'class Main {}' })

plugin.setup({
  profile = 'full',
  launcher = '/bin/sh',
  auto_install = false,
  progress = false,
  jdk_home = jdk21,
  jdk = { scan_system = false, toolchains = false },
})
local mismatch_cfg = plugin.config.options
activation.save_trust({ projects = {} })
activation.set_trust(reactor, true)
local module_jdk_opts = {
  dirs = { jdk17, jdk21 },
  scan_system = false,
  toolchains = false,
  include_env = false,
}
local module_task = gradle.run_task({ 'moduleTask' }, {
  source = module_file,
  cfg = mismatch_cfg,
  jdk_opts = module_jdk_opts,
  ensure_jdk = false,
})
check('module/reactor task created', type(module_task), 'table')
check(
  'module/reactor task selected module wrapper',
  module_task and module_task.cmd and module_task.cmd[1],
  vim.fs.joinpath(app, 'gradlew')
)
local module_task_done = vim.wait(8000, function()
  return module_task and module_task:is_complete()
end, 25)
check('module/reactor task completes', module_task_done, true)
check('module/reactor task succeeds', module_task and module_task.status, overseer.STATUS.SUCCESS)
local module_text = read_text(module_marker) or ''
check('module/reactor guard kept module wrapper', module_text:find('ARGS=moduleTask', 1, true) ~= nil, true)
check('module/reactor task used wrapper-compatible JDK 17', module_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
check('module/reactor guard did not fall back to reactor wrapper', vim.fn.filereadable(reactor_marker), 0)

local module_discovered
local module_discovery_started = gradle.discover_tasks(module_file, {
  cfg = mismatch_cfg,
  jdk_opts = module_jdk_opts,
  ensure_jdk = false,
}, function(ok, err, tasks)
  module_discovered = { ok = ok, err = err, tasks = tasks }
end)
check('module/reactor discovery started', module_discovery_started, true)
check(
  'module/reactor discovery completes',
  vim.wait(8000, function()
    return module_discovered ~= nil
  end, 25),
  true
)
check('module/reactor discovery succeeds', module_discovered and module_discovered.ok, true)
local module_task_names = {}
for _, task in ipairs(module_discovered and module_discovered.tasks or {}) do
  module_task_names[task.name] = true
end
check('module/reactor discovery parsed module task', module_task_names.moduleTask, true)
local module_discovery_text = read_text(module_marker) or ''
check(
  'module/reactor discovery used module wrapper and JDK 17',
  module_discovery_text:find('ARGS=tasks --all', 1, true) ~= nil
    and module_discovery_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil,
  true
)
check('module/reactor discovery did not use reactor wrapper', vim.fn.filereadable(reactor_marker), 0)

-- show_tasks opens the real Overseer task list.
local show_ok = gradle.show_tasks()
check('show_tasks returns true', show_ok, true)
check('Overseer window open after show_tasks', require('overseer.window').is_open(), true)
pcall(require('overseer.window').close)

vim.fn.delete(root, 'rf')
if failures == 0 then
  io.stdout:write(('GRADLE OVERSEER PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d Gradle Overseer checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
