--- Focused shared stop-action checks (direct Java + ordinary java+ DAP).
--- Run with isolated state, e.g.:
---   TMP=$(mktemp -d); XDG_CONFIG_HOME=$TMP/c XDG_DATA_HOME=$TMP/d \
---   XDG_STATE_HOME=$TMP/s XDG_CACHE_HOME=$TMP/x NVIM_LOG_FILE=$TMP/nvim.log \
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/run_stop.lua

local config = require('netbeans_lsp.config')
local dap_int = require('netbeans_lsp.integrations.dap')
local activation = require('netbeans_lsp.activation')
local panel = require('netbeans_lsp.run_panel')
local commands = require('netbeans_lsp.commands')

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

local sessions_by_id = {}
local configs = {}
local session_calls = 0
local global_unrelated_session = {
  id = 999,
  config = { type = 'java+', request = 'launch', name = 'unrelated-global' },
  on_close = {},
  disconnect_calls = {},
}
global_unrelated_session.disconnect = function(self, args)
  self.disconnect_calls[#self.disconnect_calls + 1] = vim.deepcopy(args or {})
end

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
      event_initialized = {},
    },
    before = {},
    on_session = {},
  },
  session = function()
    session_calls = session_calls + 1
    return global_unrelated_session
  end,
  sessions = function()
    return sessions_by_id
  end,
  run = function(cfg)
    configs[#configs + 1] = cfg
  end,
}
package.loaded['dap'] = fake_dap

local base_jdk = fake_jdk('base-jdk')
local cfg = config.resolve({
  profile = 'core',
  maven = { enabled = true },
  dap = { enabled = true },
  maven_jdk = base_jdk,
  gradle_jdk = base_jdk,
})
activation.save_trust({ projects = {} })
commands.setup(cfg)
dap_int.setup(cfg)

local next_port = 64000
local function add_session(root)
  next_port = next_port + 1
  dap_int._sessions()[#dap_int._sessions() + 1] = {
    debug_port = next_port,
    ls_port = next_port - 1000,
    root_dir = root,
  }
end

local function make_project(name, main_class, opts)
  opts = opts or {}
  local root = vim.fs.joinpath(tmp, name)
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
  local buf = vim.fn.bufadd(java_path)
  vim.fn.bufload(buf)
  vim.bo[buf].filetype = 'java'
  if opts.dual then
    write(vim.fs.joinpath(root, 'settings.gradle'), { "rootProject.name = 'dual-stop'" })
    write(vim.fs.joinpath(root, 'build.gradle'), { '' })
    write(vim.fs.joinpath(root, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.8-bin.zip',
    })
  end
  local dep_jar = vim.fs.joinpath(tmp, name .. '-dep.jar')
  write(dep_jar, {})
  write_exec(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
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
  return root, buf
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
  local tbl = fake_dap.listeners.after[event]
  if not tbl then
    return
  end
  local fns = {}
  for _, fn in pairs(tbl) do
    fns[#fns + 1] = fn
  end
  for _, fn in ipairs(fns) do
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

local function close_fake_session(session)
  if session.closed then
    return
  end
  session.closed = true
  sessions_by_id[session.id] = nil
  local hooks = session.on_close
  session.on_close = {}
  for _, fn in pairs(hooks) do
    fn(session)
  end
end

local function make_session(id, session_config, mode)
  local session = {
    id = id,
    config = session_config,
    closed = false,
    on_close = {},
    disconnect_calls = {},
  }
  session.disconnect = function(self, args, cb)
    self.disconnect_calls[#self.disconnect_calls + 1] = vim.deepcopy(args or {})
    if mode == 'immediate' then
      close_fake_session(self)
      if type(cb) == 'function' then
        cb()
      end
    elseif mode == 'deferred' and not self.pending_close then
      self.pending_close = function()
        close_fake_session(self)
        if type(cb) == 'function' then
          cb()
        end
      end
    elseif mode == 'close_then_error' then
      -- nvim-dap Session:disconnect closes the session before invoking the
      -- request callback, including on rejection or timeout.
      close_fake_session(self)
      if type(cb) == 'function' then
        cb({ message = 'adapter rejected disconnect' })
      end
    elseif mode == 'close_unconfirmed' then
      close_fake_session(self)
    end
  end
  return session
end

local function make_request_session(id, session_config, outcomes)
  local session = {
    id = id,
    config = session_config,
    closed = false,
    on_close = {},
    request_calls = {},
    close_calls = 0,
  }
  session.request = function(self, command, args, cb)
    self.request_calls[#self.request_calls + 1] = {
      command = command,
      args = vim.deepcopy(args or {}),
    }
    local outcome = outcomes[#self.request_calls]
    if outcome == nil then
      return
    end
    if outcome.err ~= nil then
      if type(cb) == 'function' then
        cb(outcome.err)
      end
    elseif outcome.ok then
      if type(cb) == 'function' then
        cb(nil, {})
      end
    end
  end
  session.close = function(self)
    self.close_calls = self.close_calls + 1
    close_fake_session(self)
  end
  return session
end

local function start_standard(name, root, buf)
  local before = #configs
  check_true(name .. ' launch requested', dap_int.run({
    bufnr = buf,
    root = root,
    main_class = name,
    debug = false,
  }))
  wait_until(function()
    return #configs > before
  end, name .. ' config captured')
  return configs[#configs]
end

local function wait_run_created(name)
  wait_until(function()
    local run = latest_run(name)
    return run ~= nil and run.active
  end, name .. ' run created')
  return latest_run(name)
end

local function launch_standard(name, root, buf, session_id, mode)
  local launch_cfg = start_standard(name, root, buf)
  local session = make_session(session_id, vim.deepcopy(launch_cfg), mode)
  sessions_by_id[session_id] = session
  return wait_run_created(name), session
end

-- Paused ordinary java+ DAP run: stop selected run only ------------------------
local paused_root, paused_buf = make_project('stop-paused', 'demo.PausedApp')
local paused_run, paused_session = launch_standard('demo.PausedApp', paused_root, paused_buf, 101, 'immediate')
local unrelated_session = make_session(202, {
  type = 'java+',
  request = 'launch',
  name = 'unrelated',
}, 'immediate')
sessions_by_id[202] = unrelated_session
fire('event_output', paused_session, { output = 'PAUSED_LOG\n', category = 'stdout' })
fire('event_stopped', paused_session, { reason = 'breakpoint', threadId = 1 })
wait_until(function()
  return paused_run.status == 'paused'
    and panel.log_text(paused_run.id):find('PAUSED_LOG', 1, true) ~= nil
    and next(paused_session.on_close) ~= nil
end, 'paused DAP run bound')
local stopped, direct_stopped = dap_int.stop_selected()
check('paused selected DAP stop count', stopped, 1)
check('paused selected DAP is not direct', direct_stopped, 0)
wait_until(function()
  return paused_run.status == 'terminated' and not paused_run.active
end, 'paused DAP run terminated')
check('paused DAP disconnect calls', #paused_session.disconnect_calls, 1)
check('paused DAP terminateDebuggee opts', paused_session.disconnect_calls[1] and paused_session.disconnect_calls[1].terminateDebuggee, true)
contains('paused DAP log retained', panel.log_text(paused_run.id), 'PAUSED_LOG')
contains('paused DAP terminated summary', panel.log_text(paused_run.id), '[application terminated]')
check('paused DAP close hook removed', next(paused_session.on_close), nil)
check('unrelated DAP session untouched', #unrelated_session.disconnect_calls, 0)
check('unrelated DAP session remains registered', sessions_by_id[202], unrelated_session)
check('global dap.session not consulted', session_calls, 0)
check('repeated stop after paused stop is no-op', (dap_int.stop_selected()), 0)
check('repeated stop sends no extra disconnect', #paused_session.disconnect_calls, 1)
check('listeners cleaned after paused stop', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Running DAP run stopped through command; deferred close + repeated stops -----
local running_root, running_buf = make_project('stop-running', 'demo.RunningApp')
local running_run, running_session = launch_standard('demo.RunningApp', running_root, running_buf, 102, 'deferred')
fire('event_output', running_session, { output = 'RUNNING_LOG\n', category = 'stdout' })
wait_until(function()
  return running_run.status == 'running'
    and panel.log_text(running_run.id):find('RUNNING_LOG', 1, true) ~= nil
end, 'running DAP run bound')
notes = {}
vim.cmd.NbStop()
check('command stops running DAP launch', #running_session.disconnect_calls, 1)
check('command reports requested stop awaiting confirmation', has_note('Stop requested for 1 application launch; awaiting confirmation.'), true)
check('command does not claim stopped on dispatch', has_note('Stopped 1 application launch.'), false)
check('running DAP still closing before response', running_run.active, true)
notes = {}
vim.cmd.NbStop()
check('repeated command stop sends no extra disconnect', #running_session.disconnect_calls, 1)
check_true('repeated command reports no active launch', has_note('no active application launch'))
running_session.pending_close()
wait_until(function()
  return running_run.status == 'terminated' and not running_run.active
end, 'running DAP deferred close terminated')
check('running DAP close hook removed', next(running_session.on_close), nil)
contains('running DAP log retained', panel.log_text(running_run.id), 'RUNNING_LOG')
contains('running DAP compile output retained', panel.log_text(running_run.id), 'COMPILE_OK')
check('stop after running DAP exit is no-op', (dap_int.stop({ run_id = running_run.id })), 0)
check('listeners cleaned after running DAP stop', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Already exited DAP run: no disconnect, registration cleaned -----------------
local exited_root, exited_buf = make_project('stop-exited', 'demo.ExitedApp')
local exited_run, exited_session = launch_standard('demo.ExitedApp', exited_root, exited_buf, 103, 'immediate')
fire('event_output', exited_session, { output = 'EXITED_LOG\n', category = 'stdout' })
fire('event_exited', exited_session, { exitCode = 0 })
wait_until(function()
  return exited_run.status == 'exit 0' and not exited_run.active
end, 'DAP run naturally exited')
check('already exited close hook removed', next(exited_session.on_close), nil)
check('stop already exited run returns zero', (dap_int.stop({ run_id = exited_run.id })), 0)
check('stop already exited sends no disconnect', #exited_session.disconnect_calls, 0)
contains('exited DAP log retained', panel.log_text(exited_run.id), 'EXITED_LOG')
check('listeners cleaned after natural exit', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Disconnect rejection: close hook runs before error callback ----------------
local rejected_root, rejected_buf = make_project('stop-rejected', 'demo.RejectedApp')
local rejected_run, rejected_session = launch_standard('demo.RejectedApp', rejected_root, rejected_buf, 105, 'close_then_error')
fire('event_output', rejected_session, { output = 'REJECTED_LOG\n', category = 'stdout' })
wait_until(function()
  return rejected_run.status == 'running'
    and panel.log_text(rejected_run.id):find('REJECTED_LOG', 1, true) ~= nil
    and next(rejected_session.on_close) ~= nil
end, 'rejected DAP run bound')
notes = {}
vim.cmd.NbStop()
check('rejected stop command reports request awaiting confirmation', has_note('Stop requested for 1 application launch; awaiting confirmation.'), true)
check('rejected stop command does not claim stopped', has_note('Stopped 1 application launch.'), false)
wait_until(function()
  return rejected_run.status == 'stop failed' and not rejected_run.active
    and has_note('stop failed: adapter rejected disconnect')
end, 'close-then-error DAP stop finalized as failed')
check('rejected DAP close hook removed', next(rejected_session.on_close), nil)
check('rejected DAP session closed', rejected_session.closed, true)
contains('rejected DAP log retained', panel.log_text(rejected_run.id), 'REJECTED_LOG')
contains('rejected DAP failure diagnostic', panel.log_text(rejected_run.id), '[stop failed: adapter rejected disconnect]')
check('rejected DAP does not claim application terminated', panel.log_text(rejected_run.id):find('[application terminated]', 1, true), nil)
check_true('rejected DAP notification says application may still run', has_note('application may still be running'))
check('rejected repeated stop after failure is no-op', (dap_int.stop({ run_id = rejected_run.id })), 0)
check('rejected stop sends only one disconnect', #rejected_session.disconnect_calls, 1)
check('listeners cleaned after rejected stop', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Close without disconnect confirmation: report unconfirmed -------------------
local unconfirmed_root, unconfirmed_buf = make_project('stop-unconfirmed', 'demo.UnconfirmedApp')
local unconfirmed_run, unconfirmed_session = launch_standard(
  'demo.UnconfirmedApp',
  unconfirmed_root,
  unconfirmed_buf,
  107,
  'close_unconfirmed'
)
fire('event_output', unconfirmed_session, { output = 'UNCONFIRMED_LOG\n', category = 'stdout' })
wait_until(function()
  return unconfirmed_run.status == 'running'
    and panel.log_text(unconfirmed_run.id):find('UNCONFIRMED_LOG', 1, true) ~= nil
    and next(unconfirmed_session.on_close) ~= nil
end, 'unconfirmed DAP run bound')
notes = {}
vim.cmd.NbStop()
wait_until(function()
  return unconfirmed_run.status == 'stop unconfirmed' and not unconfirmed_run.active
    and has_note('stop unconfirmed: session closed before disconnect was confirmed')
end, 'unconfirmed DAP stop finalized')
contains('unconfirmed DAP log retained', panel.log_text(unconfirmed_run.id), 'UNCONFIRMED_LOG')
contains('unconfirmed DAP diagnostic', panel.log_text(unconfirmed_run.id), '[stop unconfirmed: session closed before disconnect was confirmed]')
check('unconfirmed DAP does not claim application terminated', panel.log_text(unconfirmed_run.id):find('[application terminated]', 1, true), nil)
check_true('unconfirmed DAP notification says application may still run', has_note('application may still be running'))
check('listeners cleaned after unconfirmed stop', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Request fallback rejection stays alive, reports diagnostic, allows retry -----
local request_root, request_buf = make_project('stop-request', 'demo.RequestApp')
local request_launch_cfg = start_standard('demo.RequestApp', request_root, request_buf)
local request_session = make_request_session(106, vim.deepcopy(request_launch_cfg), {
  { err = { message = 'disconnect request rejected' } },
  { ok = true },
})
sessions_by_id[106] = request_session
local request_run = wait_run_created('demo.RequestApp')
fire('event_output', request_session, { output = 'REQUEST_LOG\n', category = 'stdout' })
wait_until(function()
  return request_run.status == 'running'
    and panel.log_text(request_run.id):find('REQUEST_LOG', 1, true) ~= nil
    and next(request_session.on_close) ~= nil
end, 'request fallback DAP run bound')
notes = {}
local request_stopped, request_direct = dap_int.stop_selected()
check('request fallback stop attempt count', request_stopped, 1)
check('request fallback stop not direct', request_direct, 0)
wait_until(function()
  return panel.log_text(request_run.id):find('[stop failed: disconnect request rejected]', 1, true) ~= nil
    and has_note('stop failed: disconnect request rejected (run is still active)')
end, 'request rejection diagnostic reported')
check('request fallback rejection keeps run active', request_run.active, true)
check('request fallback rejection keeps running status', request_run.status, 'running')
check('request fallback uses disconnect request', request_session.request_calls[1] and request_session.request_calls[1].command, 'disconnect')
check('request fallback terminateDebuggee opts', request_session.request_calls[1] and request_session.request_calls[1].args.terminateDebuggee, true)
check('request fallback does not close living session on rejection', request_session.close_calls, 0)
check('request fallback close hook remains while alive', next(request_session.on_close) ~= nil, true)
request_stopped, request_direct = dap_int.stop_selected()
check('request fallback retry dispatches second attempt', request_stopped, 1)
check('request fallback retry not direct', request_direct, 0)
check('request fallback request count after retry', #request_session.request_calls, 2)
check('request fallback retry terminateDebuggee opts', request_session.request_calls[2] and request_session.request_calls[2].args.terminateDebuggee, true)
wait_until(function()
  return request_run.status == 'terminated' and not request_run.active and request_session.closed
end, 'request fallback retry succeeded')
check('request fallback closes session after confirmed disconnect', request_session.close_calls, 1)
check('request fallback close hook removed after success', next(request_session.on_close), nil)
contains('request fallback log retained', panel.log_text(request_run.id), 'REQUEST_LOG')
contains('request fallback failure diagnostic retained', panel.log_text(request_run.id), '[stop failed: disconnect request rejected]')
contains('request fallback confirmation summary', panel.log_text(request_run.id), '[application terminated]')
check('request fallback repeated stop is no-op', (dap_int.stop({ run_id = request_run.id })), 0)
check('listeners cleaned after request fallback stop', prefix_listener_count('netbeans_lsp_app_'), 0)

-- Concurrent standard DAP and direct dual-build runs stay isolated -------------
local std_root, std_buf = make_project('stop-std-concurrent', 'demo.ConcurrentApp')
local std_run, std_session = launch_standard('demo.ConcurrentApp', std_root, std_buf, 104, 'immediate')
fire('event_output', std_session, { output = 'CONCURRENT_DAP_LOG\n', category = 'stdout' })
wait_until(function()
  return std_run.status == 'running'
end, 'concurrent DAP running')

local direct_root, direct_buf = make_project('stop-direct', 'demo.DirectApp', { dual = true })
local direct_pid_file = vim.fs.joinpath(tmp, 'direct.pid')
local direct_jdk = fake_jdk('jdk-direct', {
  '#!/bin/sh',
  'echo $$ > ' .. shq(direct_pid_file),
  'printf "DIRECT_LOG\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = direct_jdk
cfg.dap.java_path = nil
local configs_before_direct = #configs
dap_int.run({
  bufnr = direct_buf,
  root = direct_root,
  main_class = 'demo.DirectApp',
  debug = false,
})
wait_until(function()
  local run = latest_run('demo.DirectApp')
  return run and run.status == 'running'
    and vim.fn.filereadable(direct_pid_file) == 1
    and panel.log_text(run.id):find('DIRECT_LOG', 1, true) ~= nil
end, 'direct run running')
local direct_run = latest_run('demo.DirectApp')
local direct_pid = tonumber(vim.fn.readfile(direct_pid_file)[1])
check('direct launch does not use DAP launch', #configs, configs_before_direct)

stopped, direct_stopped = dap_int.stop_selected()
check('selected direct stop count', stopped, 1)
check('selected direct stop reports direct', direct_stopped, 1)
check('direct repeated stop immediately is no-op', (dap_int.stop_selected()), 0)
wait_until(function()
  return direct_run.status == 'terminated' and not direct_run.active
end, 'direct run terminated')
wait_until(function()
  local ok, ret = pcall(vim.uv.kill, direct_pid, 0)
  return not (ok and (ret == 0 or ret == true))
end, 'direct process gone')
contains('direct log retained after stop', panel.log_text(direct_run.id), 'DIRECT_LOG')
check('direct stop leaves concurrent DAP active', std_run.active, true)
check('direct stop leaves concurrent DAP untouched', #std_session.disconnect_calls, 0)
check('direct stop leaves concurrent DAP running', std_run.status, 'running')
check('direct stop leaves unrelated global session untouched', #global_unrelated_session.disconnect_calls, 0)
check('direct stop does not consult global dap.session', session_calls, 0)
check('repeated direct stop after exit is no-op', (dap_int.stop({ run_id = direct_run.id })), 0)

notes = {}
vim.cmd.NbRunStop(tostring(std_run.id))
check('explicit run id stops concurrent DAP run', #std_session.disconnect_calls, 1)
check('explicit DAP stop terminateDebuggee opts', std_session.disconnect_calls[1] and std_session.disconnect_calls[1].terminateDebuggee, true)
check_true('explicit DAP stop reports requested stop', has_note('Stop requested for 1 application launch; awaiting confirmation.'))
check('explicit DAP stop does not claim stopped on dispatch', has_note('Stopped 1 application launch.'), false)
wait_until(function()
  return std_run.status == 'terminated' and not std_run.active
end, 'concurrent DAP stopped by explicit run id')
contains('concurrent DAP log retained', panel.log_text(std_run.id), 'CONCURRENT_DAP_LOG')
contains('direct log still retained after DAP stop', panel.log_text(direct_run.id), 'DIRECT_LOG')
check('global unrelated session still untouched', #global_unrelated_session.disconnect_calls, 0)
check('explicit DAP stop does not consult global dap.session', session_calls, 0)
check('listeners cleaned after concurrent stops', prefix_listener_count('netbeans_lsp_app_'), 0)
check('repeated explicit DAP stop is no-op', (dap_int.stop({ run_id = std_run.id })), 0)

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
