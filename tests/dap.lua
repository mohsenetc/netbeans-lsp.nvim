--- Milestone 4 checks: nvim-dap integration (config/sessions), main/test
--- detection, classpath resolution, and run dispatch with a stubbed dap.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/dap.lua

local config = require('netbeans_lsp.config')
local dap_int = require('netbeans_lsp.integrations.dap')
local activation = require('netbeans_lsp.activation')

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

local function check_contains(name, text, needle)
  check(name, type(text) == 'string' and text:find(needle, 1, true) ~= nil, true)
end

-- Stub dap before any socket_enabled/setup evaluation.
local captured_run = nil
local fake_dap = {
  adapters = {},
  configurations = {},
  run = function(cfg)
    captured_run = cfg
  end,
}
package.loaded['dap'] = fake_dap

-- Profile/feature resolution ---------------------------------------------------
local full_cfg = config.resolve({ profile = 'full' })
check('full profile dap feature', full_cfg.features.dap, true)
check('full profile dap.enabled normalized', full_cfg.dap.enabled, true)
local core_cfg = config.resolve({ profile = 'core' })
check('core profile dap feature', core_cfg.features.dap, false)
local dap_on_cfg = config.resolve({ profile = 'core', dap = { enabled = true } })
check('dap.enabled=true overrides core', dap_on_cfg.features.dap, true)
local dap_off_cfg = config.resolve({ profile = 'full', dap = { enabled = false } })
check('dap.enabled=false overrides full', dap_off_cfg.features.dap, false)
local bad_cfg, bad_err = config.resolve({ dap = { enabled = 'yes' } })
check('dap.enabled validation rejects non-boolean', bad_cfg, nil)
check_contains('dap.enabled validation message', bad_err, 'dap.enabled')

-- socket_enabled matrix ---------------------------------------------------------
check_true('socket enabled full + stub dap', dap_int.socket_enabled(full_cfg))
check('socket disabled core', dap_int.socket_enabled(core_cfg), false)
check('socket disabled explicit off', dap_int.socket_enabled(dap_off_cfg), false)
package.loaded['dap'] = nil
check('socket disabled without nvim-dap', dap_int.socket_enabled(full_cfg), false)
package.loaded['dap'] = fake_dap

-- Main class detection ----------------------------------------------------------
local fqcn = dap_int._parse_main_class({
  'package demo.app;',
  '',
  'public class App {',
  '  public static void main(String[] args) {}',
  '}',
})
check('main class fqcn', fqcn, 'demo.app.App')
local fqcn2 = dap_int._parse_main_class({
  'class Helper {}',
  'public class Second {',
  '  public static void main(String[] args) {}',
  '  public static class Inner {}',
  '}',
})
check('main class picks type enclosing main', fqcn2, 'Second')
local fqcn3 = dap_int._parse_main_class({ 'public class NoMain {}' })
check('no-main falls back to first type', fqcn3, 'NoMain')
check('no type returns nil', dap_int._parse_main_class({ 'int x;' }), nil)
local fqcn4 = dap_int._parse_main_class({
  'package p.q;',
  'public record Point(int x, int y) {}',
})
check('record type detected', fqcn4, 'p.q.Point')

-- Test detection ------------------------------------------------------------------
local test_lines = {
  'package demo;',
  'import org.junit.jupiter.api.Test;',
  'class AppTest {',
  '  @Test',
  '  void greets() {}',
  '  @Test',
  '  void answers() {}',
  '  void helper() {}',
  '}',
}
local t1 = dap_int._parse_test(test_lines, 5)
check('test class', t1 and t1.class, 'demo.AppTest')
check('test method at cursor in first test', t1 and t1.method, 'greets')
local t2 = dap_int._parse_test(test_lines, 7)
check('test method at cursor in second test', t2 and t2.method, 'answers')
local t3 = dap_int._parse_test(test_lines, 8)
check('test method persists past declaration', t3 and t3.method, 'answers')
local t4 = dap_int._parse_test(test_lines, 3)
check('no method above first test', t4 and t4.method, nil)

-- Classpath command builders ------------------------------------------------------
local mvn_cmd = dap_int._maven_classpath_cmd('/x/mvn', '/root', '/tmp/cp.txt', false)
check('maven cp cmd has plugin goal', vim.tbl_contains(mvn_cmd, 'dependency:build-classpath'), true)
check('maven cp cmd outfile', vim.tbl_contains(mvn_cmd, '-Dmdep.outputFile=/tmp/cp.txt'), true)
check('maven cp cmd main runtime scope', vim.tbl_contains(mvn_cmd, '-DincludeScope=runtime'), true)
check('maven cp cmd no test scope for main', vim.tbl_contains(mvn_cmd, '-DincludeScope=test'), false)
local mvn_test_cmd = dap_int._maven_classpath_cmd('/x/mvn', '/root', '/tmp/cp.txt', true)
check('maven cp cmd test scope', vim.tbl_contains(mvn_test_cmd, '-DincludeScope=test'), true)
local init_script = dap_int._gradle_init_script()
check_contains('gradle init registers task', init_script, 'nbLspPrintClasspath')
check_contains('gradle init uses runtimeClasspath', init_script, 'runtimeClasspath')
check_contains('gradle init prints marker', init_script, 'NB_CLASSPATH:')

-- Launch config generation ---------------------------------------------------------
local cfg = dap_int.build_config(full_cfg, '/proj', {
  main_class = 'demo.App',
  label = 'demo.App',
}, { '/proj/target/classes', '/deps/a.jar' })
check('config type', cfg.type, 'java+')
check('config request', cfg.request, 'launch')
check('config mainClass', cfg.mainClass, 'demo.App')
check('config cwd', cfg.cwd, '/proj')
check('config classpath first', cfg.classPaths[1], '/proj/target/classes')
check('config stopOnEntry default', cfg.stopOnEntry, false)
local cfg_stop = dap_int.build_config(
  config.resolve({ dap = { stop_on_entry = true } }),
  '/proj',
  { main_class = 'demo.App' },
  {}
)
check('config stopOnEntry honored', cfg_stop.stopOnEntry, true)
local cfg_nodebug = dap_int.build_config(full_cfg, '/proj', {
  main_class = 'demo.App',
  no_debug = true,
}, {})
check('config noDebug when requested', cfg_nodebug.noDebug, true)
check('config noDebug absent for debug', cfg.noDebug, nil)

-- Adapter registration -------------------------------------------------------------
dap_int.setup(full_cfg)
check_true('java+ adapter registered', type(fake_dap.adapters['java+']) == 'function')
local adapter_result = nil
fake_dap.adapters['java+'](function(adapter)
  adapter_result = adapter
end, { cwd = '/proj/a' })
check('adapter without session refused via executable', adapter_result and adapter_result.type, 'executable')
dap_int._sessions()[1] = { debug_port = 9010, ls_port = 4711, root_dir = '/proj/a' }
dap_int._sessions()[2] = { debug_port = 9020, ls_port = 4712, root_dir = '/proj/b' }
fake_dap.adapters['java+'](function(adapter)
  adapter_result = adapter
end, { cwd = '/proj/a' })
check('adapter resolves port for project A', adapter_result and adapter_result.port, 9010)
fake_dap.adapters['java+'](function(adapter)
  adapter_result = adapter
end, { cwd = '/proj/b' })
check('adapter resolves port for project B', adapter_result and adapter_result.port, 9020)
fake_dap.adapters['java+'](function(adapter)
  adapter_result = adapter
end, { cwd = '/proj/c' })
check('adapter refuses unknown project', adapter_result and adapter_result.type, 'executable')
fake_dap.adapters['java+'](function(adapter)
  adapter_result = adapter
end, { request = 'attach', cwd = '/proj/a' })
check('attach config resolves project A port', adapter_result and adapter_result.port, 9010)
local attach_cfg = dap_int.build_attach_config('/proj/a', { label = 'demo.AppTest#greets' }, 4711)
check('attach config cwd', attach_cfg.cwd, '/proj/a')
check('attach config port is string', attach_cfg.port, '4711')
check('attach config request', attach_cfg.request, 'attach')
check('debug_port accessor latest', dap_int.debug_port(), 9020)
while #dap_int._sessions() > 0 do
  table.remove(dap_int._sessions())
end

-- Socket spawn: inherited environment merged with cmd_env overrides, and
-- a leader-exits-first orphan child is group-killed on startup failure.
local sock_tmp = vim.fn.tempname()
vim.fn.mkdir(sock_tmp, 'p')
sock_tmp = vim.uv.fs_realpath(sock_tmp) or sock_tmp
local env_dump = vim.fs.joinpath(sock_tmp, 'env.txt')
local fake_ok = vim.fs.joinpath(sock_tmp, 'fake-nbcode-ok.sh')
vim.fn.writefile({
  '#!/bin/sh',
  'printf "HOME=%s\\nMARKER=%s\\n" "$HOME" "$NB_MARKER" > "$NB_ENV_DUMP"',
  'for a in "$@"; do case "$a" in --start-java-language-server=listen:*) port="${a##*:}";; esac; done',
  'echo "Java Language Server listening at port $port"',
  'echo "Java Debug Server Adapter listening at port 59998"',
  'exec sleep 30',
}, fake_ok)
vim.fn.setfperm(fake_ok, 'rwxr-xr-x')
local sock_session = {
  userdir = vim.fs.joinpath(sock_tmp, 'userdir'),
  stderr_log = vim.fs.joinpath(sock_tmp, 'stderr.log'),
  root = sock_tmp,
}
vim.fn.mkdir(sock_session.userdir, 'p')
local sock_rpc = dap_int.socket_rpc(sock_session, fake_ok, nil, {
  on_exit = function() end,
}, {
  root_dir = sock_tmp,
  cmd_env = { NB_MARKER = 'yes', NB_ENV_DUMP = env_dump },
}, { startup_timeout = 10000 })
check_true('socket_rpc with fake launcher returns rpc', sock_rpc ~= nil)
local env_lines = vim.fn.readfile(env_dump)
check('socket env inherits HOME', env_lines[1], 'HOME=' .. (vim.fn.environ().HOME or ''))
check('socket env applies override', env_lines[2], 'MARKER=yes')
check('socket session debug port parsed', sock_session.debug_port, 59998)
local fake_pid = sock_session.job_pid
sock_rpc.terminate()
local function pid_alive(pid)
  if pid == nil then
    return false
  end
  local ok, ret = pcall(vim.uv.kill, pid, 0)
  return ok and (ret == 0 or ret == true)
end
local group_gone = vim.wait(10000, function()
  return not pid_alive(fake_pid)
end, 100)
check_true('socket process group gone after terminate', group_gone)

local orphan_pid_file = vim.fs.joinpath(sock_tmp, 'orphan.pid')
local fake_orphan = vim.fs.joinpath(sock_tmp, 'fake-nbcode-orphan.sh')
vim.fn.writefile({
  '#!/bin/sh',
  'sleep 30 &',
  'echo $! > "$NB_PID_FILE"',
  'exit 1',
}, fake_orphan)
vim.fn.setfperm(fake_orphan, 'rwxr-xr-x')
local orphan_session = {
  userdir = vim.fs.joinpath(sock_tmp, 'userdir2'),
  stderr_log = vim.fs.joinpath(sock_tmp, 'stderr2.log'),
  root = sock_tmp,
}
vim.fn.mkdir(orphan_session.userdir, 'p')
local orphan_rpc, orphan_err = dap_int.socket_rpc(orphan_session, fake_orphan, nil, {
  on_exit = function() end,
}, {
  root_dir = sock_tmp,
  cmd_env = { NB_PID_FILE = orphan_pid_file },
}, { startup_timeout = 3000 })
check('orphan launcher socket_rpc fails', orphan_rpc, nil)
check_true('orphan startup error reported', type(orphan_err) == 'string' and orphan_err ~= '')
local orphan_pid = tonumber(vim.fn.readfile(orphan_pid_file)[1])
check_true('orphan pid recorded', orphan_pid ~= nil)
local orphan_dead = vim.wait(10000, function()
  return not pid_alive(orphan_pid)
end, 100)
check_true('orphan child killed by group cleanup', orphan_dead)
check('confirmed cleanup keeps original userdir', orphan_session.userdir, vim.fs.joinpath(sock_tmp, 'userdir2'))

-- Run dispatch with fake mvnw + prebuilt classes ----------------------------------
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp
local root = vim.fs.joinpath(tmp, 'proj')
vim.fn.mkdir(vim.fs.joinpath(root, 'src/main/java/demo'), 'p')
vim.fn.mkdir(vim.fs.joinpath(root, 'target/classes/demo'), 'p')
vim.fn.writefile({ '<project/>' }, vim.fs.joinpath(root, 'pom.xml'))
vim.fn.writefile({ 'package demo;', 'public class App {', '  public static void main(String[] args) {}', '}' }, vim.fs.joinpath(root, 'src/main/java/demo/App.java'))
vim.fn.writefile({ 'fake class bytes' }, vim.fs.joinpath(root, 'target/classes/demo/App.class'))
local dep_jar = vim.fs.joinpath(tmp, 'fake-dep.jar')
vim.fn.writefile({}, dep_jar)
local mvnw = vim.fs.joinpath(root, 'mvnw')
vim.fn.writefile({
  '#!/bin/sh',
  'echo "$@" >> "$(dirname "$0")/mvnw.log"',
  'for a in "$@"; do case "$a" in -Dmdep.outputFile=*) out="${a#-Dmdep.outputFile=}";; esac; done',
  'if [ -n "$out" ]; then printf "%s" "' .. dep_jar .. '" > "$out"; fi',
  'exit 0',
}, mvnw)
vim.fn.setfperm(mvnw, 'rwxr-xr-x')

activation.save_trust({ projects = {} })
activation.set_trust(root, true)
local run_cfg = config.resolve({ profile = 'core', dap = { enabled = true } })
dap_int.setup(run_cfg)
-- Launch requires a live socket session for this root (registered here
-- as a fake; the real scenario exercises the actual adapter).
dap_int._sessions()[#dap_int._sessions() + 1] = { debug_port = 54321, ls_port = 4711, root_dir = root }
captured_run = nil
local buf = vim.fn.bufadd(vim.fs.joinpath(root, 'src/main/java/demo/App.java'))
vim.fn.bufload(buf)
vim.api.nvim_set_current_buf(buf)
local started = dap_int.run({ bufnr = buf, root = root, debug = true })
check_true('run initiated', started)
local flushed = vim.wait(30000, function()
  return captured_run ~= nil
end, 50)
check_true('dap.run captured config', flushed)
if captured_run then
  check('run config type', captured_run.type, 'java+')
  check('run config mainClass', captured_run.mainClass, 'demo.App')
  check('run config cwd', captured_run.cwd, root)
  check('debug run has no noDebug', captured_run.noDebug, nil)
  check_true('run classpath has target/classes', vim.tbl_contains(captured_run.classPaths, vim.fs.joinpath(root, 'target/classes')))
  check_true('run classpath has dependency jar', vim.tbl_contains(captured_run.classPaths, dep_jar))
end

-- Second launch (run mode) always recompiles and sets noDebug.
captured_run = nil
dap_int.run({ bufnr = buf, root = root, debug = false })
local flushed2 = vim.wait(30000, function()
  return captured_run ~= nil
end, 50)
check_true('second dap.run captured config', flushed2)
if captured_run then
  check('run mode sets noDebug', captured_run.noDebug, true)
end
local mvnw_log = table.concat(vim.fn.readfile(vim.fs.joinpath(root, 'mvnw.log')), '\n')
local _, compile_count = mvnw_log:gsub('compile', '')
-- 'test-compile'/'dependency:build-classpath' lines also match 'compile' in
-- build-classpath's plugin name only via its goal text; count goal lines.
local compile_lines = 0
for line in mvnw_log:gmatch('[^\n]+') do
  if line:find(' compile', 1, true) ~= nil or line:find('test%-compile', 1, true) ~= nil then
    compile_lines = compile_lines + 1
  end
end
check('compile invoked on both runs (always recompiles)', compile_lines >= 2, true)
check_contains('classpath goal invoked', mvnw_log, 'dependency:build-classpath')

-- Repeated socket start/stop leaves no open process handles.
local function process_handle_count()
  local n = 0
  vim.uv.walk(function(h)
    if h:get_type() == 'process' then
      n = n + 1
    end
  end)
  return n
end
local handles_before = process_handle_count()
for i = 1, 3 do
  local sess = {
    userdir = vim.fs.joinpath(sock_tmp, 'loop-userdir-' .. i),
    stderr_log = vim.fs.joinpath(sock_tmp, 'loop-stderr.log'),
    root = sock_tmp,
  }
  vim.fn.mkdir(sess.userdir, 'p')
  local rpc_i = dap_int.socket_rpc(sess, fake_ok, nil, { on_exit = function() end }, {
    root_dir = sock_tmp,
    cmd_env = { NB_MARKER = 'yes', NB_ENV_DUMP = env_dump },
  }, { startup_timeout = 10000 })
  check_true('socket loop iteration ' .. i .. ' started', rpc_i ~= nil)
  if rpc_i then
    rpc_i.terminate()
  end
end
vim.wait(2000)
check('no leaked process handles after start/stop cycles', process_handle_count(), handles_before)

-- Denied wrapper owner: Maven JDK resolution must not run before the gate.
local deny_root = vim.fs.joinpath(tmp, 'denyproj')
local denied_dir = vim.fs.joinpath(tmp, 'denied-bin')
vim.fn.mkdir(vim.fs.joinpath(deny_root, 'src/main/java/demo'), 'p')
vim.fn.mkdir(denied_dir, 'p')
vim.fn.writefile({ '<project/>' }, vim.fs.joinpath(deny_root, 'pom.xml'))
vim.fn.writefile(
  { 'package demo;', 'public class App {', '  public static void main(String[] args) {}', '}' },
  vim.fs.joinpath(deny_root, 'src/main/java/demo/App.java')
)
local denied_script = vim.fs.joinpath(denied_dir, 'mvnw')
vim.fn.writefile({
  '#!/bin/sh',
  'echo ran > "' .. vim.fs.joinpath(denied_dir, 'marker.txt') .. '"',
  'exit 0',
}, denied_script)
vim.fn.setfperm(denied_script, 'rwxr-xr-x')
local link_ok, link_err = pcall(vim.uv.fs_symlink, denied_script, vim.fs.joinpath(deny_root, 'mvnw'))
check_true('mvnw symlink created (' .. tostring(link_err) .. ')', link_ok)
activation.set_trust(deny_root, true)
activation.set_trust(denied_dir, false)
local maven_jdk_called = false
local deny_cfg = config.resolve({
  profile = 'core',
  dap = { enabled = true },
  maven_jdk = function()
    maven_jdk_called = true
    return nil
  end,
})
dap_int.setup(deny_cfg)
dap_int._sessions()[#dap_int._sessions() + 1] = { debug_port = 54322, root_dir = deny_root }
captured_run = nil
local deny_buf = vim.fn.bufadd(vim.fs.joinpath(deny_root, 'src/main/java/demo/App.java'))
vim.fn.bufload(deny_buf)
dap_int.run({ bufnr = deny_buf, root = deny_root, debug = true })
vim.wait(8000, function()
  return captured_run ~= nil
end, 100)
vim.wait(1000)
check('maven_jdk callback untouched on denied wrapper', maven_jdk_called, false)
check('denied wrapper script not executed', vim.fn.filereadable(vim.fs.joinpath(denied_dir, 'marker.txt')), 0)
check('denied run did not launch dap', captured_run, nil)

-- Overlapping same-root attaches: per-launch listeners, independent stops.
local stopped_jobs = {}
local real_jobstop = vim.fn.jobstop
vim.fn.jobstop = function(job)
  stopped_jobs[#stopped_jobs + 1] = job
  return real_jobstop(job)
end
local stub_sessions = {}
local stub_dap2 = {
  listeners = { after = { event_terminated = {}, event_exited = {} } },
  sessions = function()
    return stub_sessions
  end,
}
local root_x = '/proj/overlap'
local function count_stopped(job)
  local n = 0
  for _, stopped in ipairs(stopped_jobs) do
    if stopped == job then
      n = n + 1
    end
  end
  return n
end
local overlap_job1 = vim.fn.jobstart({ 'sleep', '30' })
local overlap_job2 = vim.fn.jobstart({ 'sleep', '30' })
dap_int._register_debuggee_cleanup(stub_dap2, root_x, 1111, overlap_job1, { timeout_ms = 150 })
dap_int._register_debuggee_cleanup(stub_dap2, root_x, 2222, overlap_job2, { timeout_ms = 150 })
-- Session 2222 stays live in the stub registry while 1111 terminates.
stub_sessions = { [2] = { config = { port = '2222', cwd = root_x } } }
local function fire_terminated(session)
  for _, fn in pairs(stub_dap2.listeners.after.event_terminated) do
    fn(session, {})
  end
end
fire_terminated({ config = { port = '1111', cwd = root_x } })
vim.wait(600)
check('first overlapping debuggee stopped exactly once', count_stopped(overlap_job1), 1)
check('second overlapping debuggee untouched', vim.tbl_contains(stopped_jobs, overlap_job2), false)
check(
  'first launch listeners removed',
  stub_dap2.listeners.after.event_terminated['netbeans_lsp_junit_debuggee_' .. root_x .. ':1111'],
  nil
)
check_true(
  'second launch listeners remain registered',
  stub_dap2.listeners.after.event_terminated['netbeans_lsp_junit_debuggee_' .. root_x .. ':2222'] ~= nil
)
fire_terminated({ config = { port = '2222', cwd = root_x } })
vim.wait(600)
check('second overlapping debuggee stopped exactly once', count_stopped(overlap_job2), 1)
-- Safety timeout reaps a debuggee whose attach never produced a session.
stub_sessions = {}
local real_sleep_job = vim.fn.jobstart({ 'sleep', '30' })
dap_int._register_debuggee_cleanup(stub_dap2, root_x, 3333, real_sleep_job, { timeout_ms = 50 })
vim.wait(2000, function()
  return vim.tbl_contains(stopped_jobs, real_sleep_job)
end, 50)
check('attach-failure safety timeout stops debuggee', vim.tbl_contains(stopped_jobs, real_sleep_job), true)
check('timeout teardown stops exactly once', count_stopped(real_sleep_job), 1)
check(
  'timeout removes terminated listener',
  stub_dap2.listeners.after.event_terminated['netbeans_lsp_junit_debuggee_' .. root_x .. ':3333'],
  nil
)
check(
  'timeout removes exited listener',
  stub_dap2.listeners.after.event_exited['netbeans_lsp_junit_debuggee_' .. root_x .. ':3333'],
  nil
)
vim.wait(300)
check('timeout callback stays cancelled afterwards', count_stopped(real_sleep_job), 1)
vim.fn.jobstop = real_jobstop

-- EPERM liveness probe: group state unknown -> fresh userdir on failure.
local eperm_session = {
  userdir = vim.fs.joinpath(sock_tmp, 'eperm-userdir'),
  stderr_log = vim.fs.joinpath(sock_tmp, 'eperm-stderr.log'),
  root = sock_tmp,
}
vim.fn.mkdir(eperm_session.userdir, 'p')
local real_uv_kill = vim.uv.kill
vim.uv.kill = function(pid, sig)
  if sig == 0 and type(pid) == 'number' and pid < 0 then
    return nil, 'EPERM: operation not permitted'
  end
  return real_uv_kill(pid, sig)
end
local eperm_rpc = dap_int.socket_rpc(eperm_session, fake_orphan, nil, {
  on_exit = function() end,
}, {
  root_dir = sock_tmp,
  cmd_env = { NB_PID_FILE = orphan_pid_file },
}, { startup_timeout = 2000 })
vim.uv.kill = real_uv_kill
check('eperm-probe socket_rpc fails', eperm_rpc, nil)
check_true('eperm fallback mints fresh userdir', eperm_session.userdir ~= vim.fs.joinpath(sock_tmp, 'eperm-userdir'))
check_true(
  'eperm fallback stderr under fresh session dir',
  eperm_session.stderr_log:find(eperm_session.dir, 1, true) ~= nil
    and eperm_session.userdir == vim.fs.joinpath(eperm_session.dir, 'userdir')
)
-- Clean up the still-running orphan from the patched run.
local left_pid = tonumber(vim.fn.readfile(orphan_pid_file)[1])
if left_pid ~= nil then
  pcall(vim.uv.kill, left_pid, 'sigkill')
end

-- Untrusted project is refused ------------------------------------------------------
activation.set_trust(root, false)
captured_run = nil
dap_int.run({ bufnr = buf, root = root })
vim.wait(500)
check('untrusted run does not launch', captured_run, nil)
activation.set_trust(root, true)

vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
