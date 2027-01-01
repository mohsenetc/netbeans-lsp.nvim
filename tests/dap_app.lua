--- Focused checks for application output/failure capture and the narrow
--- dual-build Maven runtime launch path (direct Java + loopback JDWP attach).
--- Run with isolated state, e.g.:
---   TMP=$(mktemp -d); XDG_CONFIG_HOME=$TMP/c XDG_DATA_HOME=$TMP/d \
---   XDG_STATE_HOME=$TMP/s XDG_CACHE_HOME=$TMP/x NVIM_LOG_FILE=$TMP/nvim.log \
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/dap_app.lua

local config = require('netbeans_lsp.config')
local dap_int = require('netbeans_lsp.integrations.dap')
local activation = require('netbeans_lsp.activation')
local panel = require('netbeans_lsp.run_panel')

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local function check_true(name, value)
  check(name, value == true, true)
end

local function contains(name, text, needle)
  check_true(name, type(text) == 'string' and text:find(needle, 1, true) ~= nil)
end

local function lacks(name, text, needle)
  check_true(name, type(text) ~= 'string' or text:find(needle, 1, true) == nil)
end

local function wait_until(pred, desc, timeout)
  local ok = vim.wait(timeout or 10000, pred, 10)
  if not ok then
    failures = failures + 1
    io.stdout:write('FAIL timeout: ' .. desc .. '\n')
  end
  return ok
end

local function shq(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

local function write_exec(path, lines)
  write(path, lines)
  vim.fn.setfperm(path, 'rwxr-xr-x')
end

local function fake_jdk(name, java_lines)
  local home = vim.fs.joinpath(tmp, name)
  write(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="21.0.9"',
    'IMPLEMENTOR="TestVendor"',
  })
  write_exec(vim.fs.joinpath(home, 'bin', 'java'), java_lines or { '#!/bin/sh', 'exit 0' })
  return home
end

local base_jdk = fake_jdk('jdk-base')

local configs = {}
local captured_main = {}
local fake_dap = {
  adapters = {},
  configurations = {},
  listeners = {
    after = {
      event_output = {},
      event_exited = {},
      event_terminated = {},
      event_stopped = {},
      event_continued = {},
      continue = {},
      launch = {},
      attach = {},
      configurationDone = {},
      disconnect = {},
    },
    before = {},
    on_session = {},
  },
  run = function(cfg)
    configs[#configs + 1] = cfg
    if cfg.mainClass then
      captured_main[cfg.mainClass] = cfg
    end
  end,
}
package.loaded['dap'] = fake_dap

local cfg = config.resolve({
  profile = 'core',
  dap = { enabled = true },
  maven_jdk = base_jdk,
  gradle_jdk = base_jdk,
})
dap_int.setup(cfg)
activation.save_trust({ projects = {} })

local next_port = 62000
local function add_session(root)
  next_port = next_port + 1
  dap_int._sessions()[#dap_int._sessions() + 1] = {
    debug_port = next_port,
    ls_port = next_port - 1000,
    root_dir = root,
  }
end

local function load_java(path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  return buf
end

local function make_project(name, opts)
  opts = opts or {}
  local root = vim.fs.joinpath(tmp, name)
  local main_class = opts.main_class or 'demo.App'
  local _, cls = main_class:match('^(.+)%.([^.]+)$')
  vim.fn.mkdir(vim.fs.joinpath(root, 'target', 'classes', 'demo'), 'p')
  write(vim.fs.joinpath(root, 'pom.xml'), { '<project/>' })
  write(vim.fs.joinpath(root, 'target', 'classes', 'demo', cls .. '.class'), { 'fake' })
  local java_path = vim.fs.joinpath(root, 'src/main/java/demo/' .. cls .. '.java')
  write(java_path, {
    'package demo;',
    'public class ' .. cls .. ' {',
    '  public static void main(String[] args) {}',
    '}',
  })
  local buf = load_java(java_path)
  if opts.dual then
    write(vim.fs.joinpath(root, 'settings.gradle'), { "rootProject.name = 'dual'" })
    write(vim.fs.joinpath(root, 'build.gradle'), { '' })
    write(vim.fs.joinpath(root, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.8-bin.zip',
    })
    write_exec(vim.fs.joinpath(root, 'gradlew'), {
      '#!/bin/sh',
      'printf "GRADLE_CALLED\\n" >> "$(dirname "$0")/gradlew.log"',
      'exit 99',
    })
  end
  local dep_jar = opts.dep_jar or vim.fs.joinpath(tmp, name .. '-dep.jar')
  write(dep_jar, {})
  write_exec(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
    'printf "%s\\n" "$*" >> "$(dirname "$0")/mvnw.log"',
    'goal=""',
    'out=""',
    'for a in "$@"; do',
    '  case "$a" in',
    '    -Dmdep.outputFile=*) out="${a#-Dmdep.outputFile=}";;',
    '    compile) goal=compile;;',
    '    dependency:build-classpath) goal=classpath;;',
    '  esac',
    'done',
    'if [ "$goal" = "compile" ]; then printf "COMPILE_OK\\n"; exit 0; fi',
    'if [ "$goal" = "classpath" ]; then printf "%s" ' .. shq(dep_jar) .. ' > "$out"; exit 0; fi',
    'exit 0',
  })
  activation.set_trust(root, true)
  add_session(root)
  return root, buf, dep_jar
end

local notes = {}
local orig_notify = vim.notify
vim.notify = function(msg)
  notes[#notes + 1] = tostring(msg)
end

local function has_note(needle)
  for _, msg in ipairs(notes) do
    if msg:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function panel_text()
  local st = panel._state()
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return ''
  end
  return table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), '\n')
end

local function latest_run(name)
  local runs = panel._state().runs
  for i = #runs, 1, -1 do
    if runs[i].name == name then
      return runs[i]
    end
  end
  return nil
end

local function fire(event, ...)
  for _, fn in pairs(fake_dap.listeners.after[event] or {}) do
    fn(...)
  end
end

local function prefix_listener_count(prefix)
  local n = 0
  for _, event in pairs(fake_dap.listeners.after) do
    for key in pairs(event) do
      if key:sub(1, #prefix) == prefix then
        n = n + 1
      end
    end
  end
  for key in pairs(fake_dap.listeners.on_session) do
    if key:sub(1, #prefix) == prefix then
      n = n + 1
    end
  end
  return n
end

local function count_occurrences(text, needle)
  local n = 0
  local init = 1
  while true do
    local a, b = text:find(needle, init, true)
    if not a then
      break
    end
    n = n + 1
    init = b + 1
  end
  return n
end

local function pid_alive(pid)
  if type(pid) ~= 'number' then
    return false
  end
  local ok, ret = pcall(vim.uv.kill, pid, 0)
  return ok and (ret == 0 or ret == true)
end

-- Standard NetBeans launch: scoped output/exception/failure capture ------------
local std_root, std_buf = make_project('standard', { main_class = 'demo.StandardApp' })
cfg.dap.java_path = nil
cfg.maven_jdk = base_jdk
notes = {}
local configs_before = #configs
check_true('standard launch started', dap_int.run({
  bufnr = std_buf,
  root = std_root,
  main_class = 'demo.StandardApp',
  debug = true,
}))
wait_until(function()
  return #configs > configs_before
end, 'standard launch config')
local std_cfg = configs[#configs]
check('standard launch uses java+ launch', std_cfg and std_cfg.request, 'launch')
wait_until(function()
  local run = latest_run('demo.StandardApp')
  return run ~= nil and run.status == 'launching'
end, 'standard launch status')

local sentinel = function() end
fake_dap.listeners.after.event_output['keep_other'] = sentinel
local copied_std = vim.deepcopy(std_cfg)
check('standard copied session config is a new table', copied_std ~= std_cfg, true)
check('standard copied session config retains identity fields', vim.deep_equal(copied_std, std_cfg), true)
local std_session = { config = copied_std, on_close = {} }
local unrelated = { config = { type = 'java+', request = 'launch', name = 'other', mainClass = 'other.App', cwd = std_root } }
fire('event_output', unrelated, { output = 'UNRELATED_OUTPUT\n', category = 'stdout' })
fire('event_exited', unrelated, { exitCode = 9 })
vim.wait(50)
check('unrelated output ignored', panel_text():find('UNRELATED_OUTPUT', 1, true), nil)
check('unrelated exit ignored', latest_run('demo.StandardApp').active, true)

fire('event_output', std_session, { output = 'APP_STDOUT\n', category = 'stdout' })
fire('event_output', std_session, { output = 'APP_STDERR\n', category = 'stderr' })
fire('event_output', std_session, { output = 'TELEMETRY_IGNORED\n', category = 'telemetry' })
wait_until(function()
  return latest_run('demo.StandardApp').status == 'running'
    and panel_text():find('APP_STDOUT', 1, true) ~= nil
    and panel_text():find('APP_STDERR', 1, true) ~= nil
end, 'standard live output')
check('telemetry output ignored', panel_text():find('TELEMETRY_IGNORED', 1, true), nil)
check_true('copied-config session bound close hook', next(std_session.on_close) ~= nil)

local exception_session = {
  config = copied_std,
  request = function(_, command, args, cb)
    if command == 'exceptionInfo' and args.threadId == 7 then
      cb(nil, {
        details = {
          typeName = 'java.lang.IllegalStateException',
          description = 'boom',
          stackTrace = 'at demo.StandardApp.main(StandardApp.java:10)',
        },
      })
    end
  end,
}
fire('event_stopped', exception_session, { reason = 'exception', threadId = 7 })
wait_until(function()
  return latest_run('demo.StandardApp').status == 'exception'
    and panel_text():find('[exception]', 1, true) ~= nil
    and panel_text():find('java.lang.IllegalStateException', 1, true) ~= nil
    and panel_text():find('boom', 1, true) ~= nil
    and panel_text():find('at demo.StandardApp.main', 1, true) ~= nil
end, 'exception capture')
contains('exception stack trace captured', panel_text(), 'at demo.StandardApp.main(StandardApp.java:10)')
fire('continue', std_session, { message = 'failed to continue' })
vim.wait(30)
check('failed continue response keeps exception status', latest_run('demo.StandardApp').status, 'exception')
fire('continue', std_session, nil)
wait_until(function()
  return latest_run('demo.StandardApp').status == 'running'
end, 'successful continue response resumes status')
fire('event_output', std_session, { output = 'TAIL_MARKER\n', category = 'stdout' })
fire('event_exited', std_session, { exitCode = 1 })
wait_until(function()
  local run = latest_run('demo.StandardApp')
  return run and run.status == 'failed (exit 1)' and not run.active
    and panel_text():find('[application failed: exit code 1]', 1, true) ~= nil
    and panel_text():find('TAIL_MARKER', 1, true) ~= nil
end, 'standard failure status and rendered panel')
contains('standard failure summary in panel', panel_text(), '[application failed: exit code 1]')
contains('standard failure keeps output tail', panel_text(), 'TAIL_MARKER')
check_true('standard failure notification emitted', has_note('application failed (exit code 1)') and has_note('TAIL_MARKER'))
check('unrelated listener preserved after cleanup', fake_dap.listeners.after.event_output['keep_other'], sentinel)
check('launch listeners cleaned after standard exit', prefix_listener_count('netbeans_lsp_app_'), 0)
check('copied-config close hook removed on exit', next(std_session.on_close), nil)
fake_dap.listeners.after.event_output['keep_other'] = nil

-- Standard launch success and termination without exit code --------------------
notes = {}
configs_before = #configs
dap_int.run({ bufnr = std_buf, root = std_root, main_class = 'demo.StandardOk', debug = false })
wait_until(function()
  return #configs > configs_before
end, 'standard ok config')
local ok_cfg = configs[#configs]
local ok_session = { config = vim.deepcopy(ok_cfg), on_close = {} }
fire('launch', ok_session, nil)
fire('event_output', ok_session, { output = 'OK_OUT\n', category = 'stdout' })
fire('event_exited', ok_session, { exitCode = 0 })
wait_until(function()
  local run = latest_run('demo.StandardOk')
  return run and run.status == 'exit 0' and not run.active
end, 'standard success status')
lacks('successful app has no failure summary', panel_text(), 'application failed')

configs_before = #configs
dap_int.run({ bufnr = std_buf, root = std_root, main_class = 'demo.StandardTerm', debug = false })
wait_until(function()
  return #configs > configs_before
end, 'standard term config')
local term_cfg = configs[#configs]
local term_session = { config = vim.deepcopy(term_cfg), on_close = {} }
fire('event_output', term_session, { output = 'TERM_OUT\n', category = 'stdout' })
fire('event_terminated', term_session)
wait_until(function()
  local run = latest_run('demo.StandardTerm')
  return run and run.status == 'terminated' and not run.active
end, 'standard terminated status')
contains('terminated summary in panel', panel_text(), '[application terminated]')
check('listeners cleaned after termination', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Identical ordinary launch configs stay distinct; session close hook cleans ---
local same_root, same_buf = make_project('same', { main_class = 'demo.Same' })
configs_before = #configs
dap_int.run({ bufnr = same_buf, root = same_root, main_class = 'demo.Same', debug = false })
wait_until(function()
  return #configs > configs_before
end, 'first identical config capture')
local cfg_a = configs[#configs]
wait_until(function()
  local run = latest_run('demo.Same')
  return run ~= nil and run.active
end, 'first identical launch run')
local run_a = latest_run('demo.Same')
local count_after_a = #configs
dap_int.run({ bufnr = same_buf, root = same_root, main_class = 'demo.Same', debug = false })
wait_until(function()
  return #configs > count_after_a
end, 'second identical config capture')
local cfg_b = configs[#configs]
wait_until(function()
  local run = latest_run('demo.Same')
  return run ~= nil and run.id ~= run_a.id and run.active
end, 'second identical launch run')
local run_b = latest_run('demo.Same')
check('same-target launches have distinct config tables', cfg_a ~= cfg_b, true)
check('same-target standard config names are unique', cfg_a.name ~= cfg_b.name, true)
contains('first config name carries unique run id', cfg_a.name, '#' .. run_a.id)
contains('second config name carries unique run id', cfg_b.name, '#' .. run_b.id)
local extra_internal_field = false
for _, launch_cfg in ipairs({ cfg_a, cfg_b }) do
  for key in pairs(launch_cfg) do
    if key:sub(1, 1) == '_' then
      extra_internal_field = true
    end
  end
end
check('launch config has no internal marker fields', extra_internal_field, false)
local copy_a = vim.deepcopy(cfg_a)
local copy_b = vim.deepcopy(cfg_b)
check('first session config is a real-world copy', copy_a ~= cfg_a and vim.deep_equal(copy_a, cfg_a), true)
check('second session config is a real-world copy', copy_b ~= cfg_b and vim.deep_equal(copy_b, cfg_b), true)
local session_a = { config = copy_a, on_close = {} }
local session_b = { config = copy_b, on_close = {} }
fire('event_stopped', session_a, { reason = 'breakpoint', threadId = 1 })
wait_until(function()
  return run_a.status == 'paused' and next(session_a.on_close) ~= nil
end, 'copied standard config breakpoint match')
check('breakpoint in first copy leaves second copy launching', run_b.status, 'launching')
fire('continue', session_a, { message = 'cannot continue' })
vim.wait(30)
check('failed continue on copied config stays paused', run_a.status, 'paused')
fire('continue', session_a, nil)
wait_until(function()
  return run_a.status == 'running'
end, 'continued copied standard config')
fire('event_output', session_a, { output = 'SAME_A\n', category = 'stdout' })
wait_until(function()
  return panel.log_text(run_a.id):find('SAME_A', 1, true) ~= nil
    and next(session_a.on_close) ~= nil
end, 'first identical launch output and close hook')
check('identical launch output not leaked to second run', panel.log_text(run_b.id):find('SAME_A', 1, true), nil)
local hook_count = 0
for _ in pairs(session_a.on_close) do
  hook_count = hook_count + 1
end
check('one close hook registered per launch', hook_count, 1)
for _, hook in pairs(session_a.on_close) do
  hook(session_a)
end
wait_until(function()
  return run_a.status == 'terminated' and not run_a.active
end, 'session close hook finalizes first launch')
check('close hook removes itself', next(session_a.on_close), nil)
check('closing first session leaves second launch active', run_b.active, true)
check('closing first session does not finish second launch', run_b.status, 'launching')
lacks('first close summary not in second run', panel.log_text(run_b.id), 'application terminated')
fire('event_output', session_b, { output = 'SAME_B\n', category = 'stdout' })
wait_until(function()
  return panel.log_text(run_b.id):find('SAME_B', 1, true) ~= nil and next(session_b.on_close) ~= nil
end, 'second identical launch remains bound')
check('second identical launch output not leaked to first', panel.log_text(run_a.id):find('SAME_B', 1, true), nil)
fire('event_terminated', session_b)
wait_until(function()
  return run_b.status == 'terminated' and not run_b.active
end, 'second identical launch terminated via copied config')
check('second launched session hook removed', next(session_b.on_close), nil)
-- Re-arm a fresh launch for exit code termination on copied standard config.
local run_c_cfg_index = #configs
dap_int.run({ bufnr = same_buf, root = same_root, main_class = 'demo.Same', debug = false })
wait_until(function()
  return #configs > run_c_cfg_index
end, 'third same-target config capture')
local cfg_c = configs[#configs]
wait_until(function()
  local run = latest_run('demo.Same')
  return run and run.active and run.id ~= run_a.id and run.id ~= run_b.id
end, 'third same-target launch run')
local run_c = latest_run('demo.Same')
local session_c = { config = vim.deepcopy(cfg_c), on_close = {} }
fire('event_exited', session_c, { exitCode = 0 })
wait_until(function()
  return run_c.status == 'exit 0' and not run_c.active
end, 'third same-target copied-config launch exits')
check('third copied-config session hook removed', next(session_c.on_close), nil)
check('listeners cleaned after same-target launches', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Dual-build Maven+Gradle: NbRun uses resolved Maven classpath, no DAP launch --
local dual_run_root, dual_run_buf, dual_run_dep = make_project('dual-run', {
  main_class = 'demo.DualRunApp',
  dual = true,
})
local dual_run_log = vim.fs.joinpath(tmp, 'dual-run-java.log')
local dual_run_jdk = fake_jdk('jdk-dual-run', {
  '#!/bin/sh',
  'printf "SPAWNED\\n" >> ' .. shq(dual_run_log),
  'printf "JAVA_HOME=%s\\n" "$JAVA_HOME" >> ' .. shq(dual_run_log),
  'for a in "$@"; do printf "ARG=%s\\n" "$a" >> ' .. shq(dual_run_log) .. '; done',
  'printf "DUAL_RUN_START\\n"',
  'printf "DUAL_RUN_STDERR\\n" >&2',
  'sleep 1',
  'printf "DUAL_RUN_DONE\\n"',
  'exit 0',
})
cfg.dap.java_path = nil
cfg.maven_jdk = dual_run_jdk
notes = {}
configs_before = #configs
check_true('dual NbRun started', dap_int.run({
  bufnr = dual_run_buf,
  root = dual_run_root,
  main_class = 'demo.DualRunApp',
  args = '--port "8080" two',
  debug = false,
}))
wait_until(function()
  local run = latest_run('demo.DualRunApp')
  return run and run.status == 'running'
    and panel_text():find('DUAL_RUN_START', 1, true) ~= nil
    and panel_text():find('DUAL_RUN_STDERR', 1, true) ~= nil
end, 'dual NbRun live output')
local dual_run = latest_run('demo.DualRunApp')
check('dual NbRun output visible before exit', dual_run and dual_run.status, 'running')
check('dual NbRun does not wait for DONE yet', panel_text():find('DUAL_RUN_DONE', 1, true), nil)
check('dual NbRun does not use NetBeans DAP launch', #configs, configs_before)
check('dual NbRun does not invoke Gradle wrapper', vim.fn.filereadable(vim.fs.joinpath(dual_run_root, 'gradlew.log')), 0)
wait_until(function()
  local run = latest_run('demo.DualRunApp')
  return run and run.status == 'exit 0' and not run.active
end, 'dual NbRun exit')
contains('dual NbRun captures final output', panel_text(), 'DUAL_RUN_DONE')
lacks('dual NbRun has no failure summary', panel_text(), 'application failed')
local dual_run_args = table.concat(vim.fn.readfile(dual_run_log), '\n')
check('dual NbRun spawns once', count_occurrences(dual_run_args, 'SPAWNED'), 1)
contains('dual NbRun uses Maven JDK home', dual_run_args, 'JAVA_HOME=' .. dual_run_jdk)
contains('dual NbRun has classpath flag', dual_run_args, 'ARG=-cp')
local dual_run_cp = vim.fs.joinpath(dual_run_root, 'target', 'classes') .. ':' .. dual_run_dep
contains('dual NbRun uses resolved Maven classpath', dual_run_args, 'ARG=' .. dual_run_cp)
contains('dual NbRun main class argument', dual_run_args, 'ARG=demo.DualRunApp')
contains('dual NbRun preserves arg value', dual_run_args, 'ARG=--port')
contains('dual NbRun strips quotes in arg', dual_run_args, 'ARG=8080')
contains('dual NbRun preserves extra arg', dual_run_args, 'ARG=two')
lacks('dual NbRun has no suspend agent', dual_run_args, '-agentlib:jdwp')
local dual_mvn = table.concat(vim.fn.readfile(vim.fs.joinpath(dual_run_root, 'mvnw.log')), '\n')
contains('dual NbRun compiles with Maven', dual_mvn, ' compile')
contains('dual NbRun resolves Maven classpath', dual_mvn, 'dependency:build-classpath')
contains('dual NbRun classpath requests runtime scope', dual_mvn, '-DincludeScope=runtime')
lacks('dual NbRun classpath excludes test scope', dual_mvn, '-DincludeScope=test')

-- Dual-build NbRun failure status/diagnostics ---------------------------------
local dual_fail_root, dual_fail_buf = make_project('dual-fail', {
  main_class = 'demo.DualFailApp',
  dual = true,
})
local dual_fail_jdk = fake_jdk('jdk-dual-fail', {
  '#!/bin/sh',
  'printf "FAIL_STDOUT\\n"',
  'printf "FAIL_STDERR\\n" >&2',
  'exit 5',
})
cfg.maven_jdk = dual_fail_jdk
notes = {}
configs_before = #configs
dap_int.run({
  bufnr = dual_fail_buf,
  root = dual_fail_root,
  main_class = 'demo.DualFailApp',
  debug = false,
})
wait_until(function()
  local run = latest_run('demo.DualFailApp')
  return run and run.status == 'failed (exit 5)' and not run.active
end, 'dual NbRun failure')
contains('dual failure captures stdout', panel_text(), 'FAIL_STDOUT')
contains('dual failure captures stderr', panel_text(), 'FAIL_STDERR')
contains('dual failure summary in panel', panel_text(), '[application failed: exit code 5]')
check_true('dual failure notification includes tail', has_note('application failed (exit code 5)') and has_note('FAIL_STDERR'))
check('dual failure does not use DAP launch', #configs, configs_before)
check('dual failure does not invoke Gradle wrapper', vim.fn.filereadable(vim.fs.joinpath(dual_fail_root, 'gradlew.log')), 0)

-- Dual-build NbDebug: direct suspended JDWP Java + existing adapter attach ----
local dual_dbg_root, dual_dbg_buf, dual_dbg_dep = make_project('dual-debug', {
  main_class = 'demo.DualDebugApp',
  dual = true,
})
local dual_dbg_log = vim.fs.joinpath(tmp, 'dual-debug-java.log')
local dual_dbg_pid = vim.fs.joinpath(tmp, 'dual-debug.pid')
local dual_dbg_jdk = fake_jdk('jdk-dual-debug', {
  '#!/bin/sh',
  'printf "SPAWNED\\n" >> ' .. shq(dual_dbg_log),
  'printf "JAVA_HOME=%s\\n" "$JAVA_HOME" >> ' .. shq(dual_dbg_log),
  'for a in "$@"; do printf "ARG=%s\\n" "$a" >> ' .. shq(dual_dbg_log) .. '; done',
  'echo $$ > ' .. shq(dual_dbg_pid),
  'printf "DEBUG_APP_READY\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = dual_dbg_jdk
dap_int._attach_timeout_ms = 200
notes = {}
configs_before = #configs
check_true('dual NbDebug started', dap_int.run({
  bufnr = dual_dbg_buf,
  root = dual_dbg_root,
  main_class = 'demo.DualDebugApp',
  args = '--flag value',
  debug = true,
}))
wait_until(function()
  return #configs > configs_before
end, 'dual debug attach config')
local attach_cfg = configs[#configs]
check('dual debug uses attach config', attach_cfg and attach_cfg.request, 'attach')
check('dual debug config type', attach_cfg and attach_cfg.type, 'java+')
check('dual debug cwd', attach_cfg and attach_cfg.cwd, dual_dbg_root)
check('dual debug host', attach_cfg and attach_cfg.hostName, '127.0.0.1')
check('dual debug port is string', attach_cfg and type(attach_cfg.port), 'string')
check('dual debug avoids NetBeans launch config', captured_main['demo.DualDebugApp'], nil)
local copied_attach = vim.deepcopy(attach_cfg)
check('dual debug copied attach config is a new table', copied_attach ~= attach_cfg, true)
check('dual debug copied attach config retains fields', vim.deep_equal(copied_attach, attach_cfg), true)
local dbg_session = {
  config = copied_attach,
  on_close = {},
  request = function(_, command, _, cb)
    if command == 'exceptionInfo' then
      cb(nil, { details = { typeName = 'java.lang.RuntimeException', description = 'debug boom' } })
    end
  end,
}
fire('attach', dbg_session, nil)
fire('configurationDone', dbg_session, nil)
wait_until(function()
  return next(dbg_session.on_close) ~= nil and vim.fn.filereadable(dual_dbg_pid) == 1
end, 'dual debug session close hook and pid')
local pid = tonumber(vim.fn.readfile(dual_dbg_pid)[1])
check_true('dual debug process pid recorded', pid ~= nil and pid_alive(pid))
vim.wait(320, function()
  return latest_run('demo.DualDebugApp').status == 'launch failed'
end, 20)
check('successful attach cancels startup timeout', latest_run('demo.DualDebugApp').status, 'running')
check_true('successful attach keeps process alive past timeout', pid_alive(pid))
check_true('successful attach keeps listeners active', prefix_listener_count('netbeans_lsp_app_') > 0)
wait_until(function()
  local run = latest_run('demo.DualDebugApp')
  return run and run.status == 'running' and panel_text():find('DEBUG_APP_READY', 1, true) ~= nil
end, 'dual debug process output')
local dbg_args = table.concat(vim.fn.readfile(dual_dbg_log), '\n')
check('dual debug spawns once', count_occurrences(dbg_args, 'SPAWNED'), 1)
contains('dual debug uses Maven JDK home', dbg_args, 'JAVA_HOME=' .. dual_dbg_jdk)
contains(
  'dual debug JDWP suspend flag and port',
  dbg_args,
  'ARG=-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:' .. attach_cfg.port
)
lacks('dual debug never uses suspend=n', dbg_args, 'suspend=n')
local dbg_cp = vim.fs.joinpath(dual_dbg_root, 'target', 'classes') .. ':' .. dual_dbg_dep
contains('dual debug uses resolved Maven classpath', dbg_args, 'ARG=' .. dbg_cp)
contains('dual debug main class argument', dbg_args, 'ARG=demo.DualDebugApp')
contains('dual debug preserves arg', dbg_args, 'ARG=--flag')
contains('dual debug preserves arg value', dbg_args, 'ARG=value')
check('dual debug does not invoke Gradle wrapper', vim.fn.filereadable(vim.fs.joinpath(dual_dbg_root, 'gradlew.log')), 0)

fire('event_stopped', dbg_session, { reason = 'exception', threadId = 3 })
wait_until(function()
  return latest_run('demo.DualDebugApp').status == 'exception'
    and panel_text():find('java.lang.RuntimeException', 1, true) ~= nil
    and panel_text():find('debug boom', 1, true) ~= nil
end, 'dual debug exception capture')
fire('continue', dbg_session, nil)
wait_until(function()
  return latest_run('demo.DualDebugApp').status == 'running'
end, 'dual debug successful continue response')
local unrelated_attach = {
  config = { type = 'java+', request = 'attach', name = 'other', cwd = dual_dbg_root, hostName = '127.0.0.1', port = '1' },
}
fire('event_output', unrelated_attach, { output = 'UNRELATED_DEBUG_OUT\n', category = 'stdout' })
fire('event_terminated', unrelated_attach, {})
vim.wait(80)
check('unrelated debug event ignored', latest_run('demo.DualDebugApp').status, 'running')
check('unrelated debug output ignored', panel_text():find('UNRELATED_DEBUG_OUT', 1, true), nil)
check_true('unrelated debug event keeps process alive', pid_alive(pid))
check_true('dual debug listeners active while running', prefix_listener_count('netbeans_lsp_app_') > 0)

fire('event_terminated', dbg_session, {})
wait_until(function()
  local run = latest_run('demo.DualDebugApp')
  return run and run.status == 'terminated' and not run.active
end, 'dual debug terminated status', 5000)
wait_until(function()
  return not pid_alive(pid)
end, 'dual debug process cleanup', 5000)
contains('dual debug termination summary', panel_text(), '[application terminated]')
check('dual debug listeners cleaned after termination', prefix_listener_count('netbeans_lsp_app_'), 0)
check('dual debug close hook removed after termination', next(dbg_session.on_close), nil)
check('dual debug spawns stay single after cleanup', count_occurrences(table.concat(vim.fn.readfile(dual_dbg_log), '\n'), 'SPAWNED'), 1)
check('dual debug termination is not failure', has_note('application failed'), false)

-- Scoped stop capability for direct processes and VimLeavePre cleanup ----------
dap_int._attach_timeout_ms = 15000
local stop_a_root, stop_a_buf = make_project('dual-stop-a', {
  main_class = 'demo.StopA',
  dual = true,
})
local stop_a_pid = vim.fs.joinpath(tmp, 'stop-a.pid')
local stop_a_jdk = fake_jdk('jdk-stop-a', {
  '#!/bin/sh',
  'echo $$ > ' .. shq(stop_a_pid),
  'printf "STOP_A_READY\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = stop_a_jdk
cfg.dap.java_path = nil
notes = {}
dap_int.run({
  bufnr = stop_a_buf,
  root = stop_a_root,
  main_class = 'demo.StopA',
  debug = false,
})
wait_until(function()
  local run = latest_run('demo.StopA')
  return run and run.status == 'running'
    and vim.fn.filereadable(stop_a_pid) == 1
    and panel_text():find('STOP_A_READY', 1, true) ~= nil
end, 'direct stop A running')
local stop_a_run = latest_run('demo.StopA')
local stop_a_pid_value = tonumber(vim.fn.readfile(stop_a_pid)[1])
check_true('direct stop A pid alive', pid_alive(stop_a_pid_value))

local stop_b_root, stop_b_buf = make_project('dual-stop-b', {
  main_class = 'demo.StopB',
  dual = true,
})
local stop_b_pid = vim.fs.joinpath(tmp, 'stop-b.pid')
local stop_b_jdk = fake_jdk('jdk-stop-b', {
  '#!/bin/sh',
  'echo $$ > ' .. shq(stop_b_pid),
  'printf "STOP_B_READY\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = stop_b_jdk
dap_int.run({
  bufnr = stop_b_buf,
  root = stop_b_root,
  main_class = 'demo.StopB',
  debug = false,
})
wait_until(function()
  local run = latest_run('demo.StopB')
  return run and run.status == 'running'
    and vim.fn.filereadable(stop_b_pid) == 1
    and panel_text():find('STOP_B_READY', 1, true) ~= nil
end, 'direct stop B running')
local stop_b_run = latest_run('demo.StopB')
local stop_b_pid_value = tonumber(vim.fn.readfile(stop_b_pid)[1])
check('stop without selector does nothing', dap_int.stop({}), 0)
check('scoped stop by run id stops one launch', dap_int.stop({ run_id = stop_a_run.id }), 1)
wait_until(function()
  return stop_a_run.status == 'terminated' and not stop_a_run.active
end, 'direct stop A terminated', 5000)
wait_until(function()
  return not pid_alive(stop_a_pid_value)
end, 'direct stop A process gone', 5000)
check('stopping A leaves B active', stop_b_run.active, true)
check('stopping A leaves B running', stop_b_run.status, 'running')
check_true('stopping A keeps B process alive', pid_alive(stop_b_pid_value))
check('scoped stop by root stops matching launch', dap_int.stop({ root = stop_b_root }), 1)
wait_until(function()
  return stop_b_run.status == 'terminated' and not stop_b_run.active
end, 'direct stop B terminated', 5000)
wait_until(function()
  return not pid_alive(stop_b_pid_value)
end, 'direct stop B process gone', 5000)
check('scoped stop does not report failure', has_note('application failed'), false)

local leave_root, leave_buf = make_project('dual-leave', {
  main_class = 'demo.LeaveApp',
  dual = true,
})
local leave_pid = vim.fs.joinpath(tmp, 'leave.pid')
local leave_jdk = fake_jdk('jdk-leave', {
  '#!/bin/sh',
  'echo $$ > ' .. shq(leave_pid),
  'printf "LEAVE_READY\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = leave_jdk
notes = {}
dap_int.run({
  bufnr = leave_buf,
  root = leave_root,
  main_class = 'demo.LeaveApp',
  debug = false,
})
wait_until(function()
  local run = latest_run('demo.LeaveApp')
  return run and run.status == 'running'
    and vim.fn.filereadable(leave_pid) == 1
    and panel_text():find('LEAVE_READY', 1, true) ~= nil
end, 'direct leave app running')
local leave_run = latest_run('demo.LeaveApp')
local leave_pid_value = tonumber(vim.fn.readfile(leave_pid)[1])
check_true('leave app pid alive', pid_alive(leave_pid_value))
vim.api.nvim_exec_autocmds('VimLeavePre', { modeline = false })
wait_until(function()
  return not pid_alive(leave_pid_value)
end, 'VimLeavePre kills direct process', 5000)
wait_until(function()
  return leave_run.status == 'terminated' and not leave_run.active
end, 'VimLeavePre terminates panel status', 5000)
check('VimLeavePre cleanup is not failure', has_note('application failed'), false)

-- Missing attach callbacks fail via bounded startup timeout and clean up -------
local timeout_root, timeout_buf = make_project('dual-timeout', {
  main_class = 'demo.TimeoutApp',
  dual = true,
})
local timeout_pid = vim.fs.joinpath(tmp, 'timeout.pid')
local timeout_jdk = fake_jdk('jdk-timeout', {
  '#!/bin/sh',
  'echo $$ > ' .. shq(timeout_pid),
  'printf "TIMEOUT_READY\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = timeout_jdk
dap_int._attach_timeout_ms = 500
notes = {}
configs_before = #configs
dap_int.run({
  bufnr = timeout_buf,
  root = timeout_root,
  main_class = 'demo.TimeoutApp',
  debug = true,
})
wait_until(function()
  return #configs > configs_before
end, 'timeout attach config')
wait_until(function()
  return vim.fn.filereadable(timeout_pid) == 1
end, 'timeout process pid recorded', 2000)
local timeout_pid_value = tonumber(vim.fn.readfile(timeout_pid)[1])
wait_until(function()
  local run = latest_run('demo.TimeoutApp')
  return run and run.status == 'launch failed' and not run.active
end, 'startup timeout status', 3000)
wait_until(function()
  return panel_text():find('timed out waiting for debug adapter to attach', 1, true) ~= nil
end, 'startup timeout panel diagnostic', 2000)
contains('startup timeout panel summary', panel_text(), '[launch failed: timed out waiting for debug adapter to attach]')
check_true('startup timeout notified', has_note('timed out waiting for debug adapter to attach'))
wait_until(function()
  return not pid_alive(timeout_pid_value)
end, 'startup timeout kills process', 5000)
check('startup timeout listeners cleaned', prefix_listener_count('netbeans_lsp_app_'), 0)
dap_int._attach_timeout_ms = 15000

vim.notify = orig_notify
panel.close()
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
