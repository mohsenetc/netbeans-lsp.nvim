--- Focused F5 / command / run-panel integration checks for step 5.
--- Run with isolated state, e.g.:
---   TMP=$(mktemp -d); XDG_CONFIG_HOME=$TMP/c XDG_DATA_HOME=$TMP/d \
---   XDG_STATE_HOME=$TMP/s XDG_CACHE_HOME=$TMP/x NVIM_LOG_FILE=$TMP/nvim.log \
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/run_ui.lua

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

local base_jdk = fake_jdk('base-jdk')
local base_cfg = {
  profile = 'core',
  maven = { enabled = true },
  dap = { enabled = true, preset = true },
  maven_jdk = base_jdk,
  gradle_jdk = base_jdk,
}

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

local active_session = nil
local continue_calls = 0
local breakpoint_calls = 0
local configs = {}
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
    return active_session
  end,
  continue = function()
    continue_calls = continue_calls + 1
  end,
  toggle_breakpoint = function()
    breakpoint_calls = breakpoint_calls + 1
  end,
  set_breakpoint = function() end,
  step_into = function() end,
  step_over = function() end,
  step_out = function() end,
  run_last = function() end,
  repl = { open = function() end },
  run = function(cfg)
    configs[#configs + 1] = cfg
  end,
}
package.loaded['dap'] = fake_dap

local cfg = config.resolve(base_cfg)
local next_port = 63000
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
  vim.bo[buf].filetype = 'java'
  return buf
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
  local buf = load_java(java_path)
  if opts.dual then
    write(vim.fs.joinpath(root, 'settings.gradle'), { "rootProject.name = 'dual-ui'" })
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
  local dep_jar = vim.fs.joinpath(tmp, name .. '-dep.jar')
  write(dep_jar, {})
  local marker = vim.fs.joinpath(root, 'mvnw-ran.txt')
  write_exec(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
    'printf "ran\\n" >> ' .. shq(marker),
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
  if opts.trusted == false then
    activation.set_trust(root, false)
  else
    activation.set_trust(root, true)
  end
  add_session(root)
  return root, buf, dep_jar, marker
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

local function panel_text()
  local st = panel._state()
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return ''
  end
  return table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), '\n')
end

local function panel_window_count()
  local st = panel._state()
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return 0
  end
  return #vim.fn.win_findbuf(st.buf)
end

local function press_current(lhs)
  local mapping = vim.fn.maparg(lhs, 'n', false, true)
  check_true('mapping present for ' .. lhs, type(mapping) == 'table' and type(mapping.callback) == 'function')
  if type(mapping) == 'table' and type(mapping.callback) == 'function' then
    mapping.callback()
  end
end

activation.save_trust({ projects = {} })
commands.setup(cfg)
dap_int.setup(cfg)

local orig_win = vim.api.nvim_get_current_win()
local function focus_original()
  if vim.api.nvim_win_is_valid(orig_win) then
    vim.api.nvim_set_current_win(orig_win)
  end
end

-- F5 trust gate: no panel/run/execution until trusted, then synchronous open ---
local untrusted_root, untrusted_buf, _, untrusted_marker = make_project('untrusted', 'demo.UntrustedApp', {
  trusted = false,
})
vim.api.nvim_set_current_buf(untrusted_buf)
local runs_before = #panel._state().runs
notes = {}
press_current('<F5>')
vim.wait(50)
check('untrusted F5 does not open panel', panel.is_open(), false)
check('untrusted F5 creates no run', #panel._state().runs, runs_before)
check('untrusted F5 does not execute build wrapper', vim.fn.filereadable(untrusted_marker), 0)
check_true('untrusted F5 notification preserved', has_note('not trusted'))
check('untrusted F5 did not launch dap', #configs, 0)

activation.set_trust(untrusted_root, true)
notes = {}
runs_before = #panel._state().runs
local configs_before = #configs
press_current('<F5>')
check('trusted F5 opens panel synchronously', panel.is_open(), true)
check('trusted F5 creates exactly one run synchronously', #panel._state().runs, runs_before + 1)
check('trusted F5 creates one panel window', panel_window_count(), 1)
check('trusted F5 run name', latest_run('demo.UntrustedApp') and latest_run('demo.UntrustedApp').name, 'demo.UntrustedApp')
wait_until(function()
  local run = latest_run('demo.UntrustedApp')
  return #configs > configs_before and run and run.status == 'launching'
    and panel_text():find('COMPILE_OK', 1, true) ~= nil
end, 'trusted F5 dap launch')
check('trusted F5 still has one run after compile', #panel._state().runs, runs_before + 1)
check('trusted F5 still has one panel window', panel_window_count(), 1)
contains('trusted F5 compile output streamed', panel_text(), 'COMPILE_OK')
local f5_run = latest_run('demo.UntrustedApp')
check('trusted F5 run reaches launching', f5_run and f5_run.status, 'launching')

-- F5 continues existing/unrelated session, preserves breakpoints ---------------
active_session = { id = 77 }
panel.close()
check('panel hidden before unrelated F5 continue', panel.is_open(), false)
local runs_with_session = #panel._state().runs
local configs_with_session = #configs
local continue_before = continue_calls
local bp_before = breakpoint_calls
press_current('<F5>')
check('F5 with active session continues it', continue_calls, continue_before + 1)
check('F5 continue creates no new run', #panel._state().runs, runs_with_session)
check('F5 continue does not start a new dap launch', #configs, configs_with_session)
check('F5 continue does not auto-open hidden panel', panel.is_open(), false)
press_current('<F9>')
check('F9 breakpoint mapping still toggles', breakpoint_calls, bp_before + 1)
active_session = nil

-- NbRun prompt panel, hidden-panel no-reopen, NbRunLog reopen/restore ----------
local ui_root, ui_buf = make_project('ui-run', 'demo.UiRunApp', { dual = true })
local ui_log = vim.fs.joinpath(tmp, 'ui-run-java.log')
local ui_jdk = fake_jdk('jdk-ui-run', {
  '#!/bin/sh',
  'printf "UI_RUN_READY\\n"',
  'sleep 1',
  'printf "UI_RUN_LATE\\n"',
  'exit 0',
})
cfg.maven_jdk = ui_jdk
cfg.dap.java_path = nil
vim.api.nvim_set_current_buf(ui_buf)
focus_original()
runs_before = #panel._state().runs
vim.cmd.NbRun()
check('NbRun opens panel synchronously', panel.is_open(), true)
check('NbRun creates exactly one run', #panel._state().runs, runs_before + 1)
check('NbRun creates one panel window', panel_window_count(), 1)
wait_until(function()
  local run = latest_run('demo.UiRunApp')
  return run and run.status == 'running' and panel_text():find('UI_RUN_READY', 1, true) ~= nil
end, 'NbRun live output')
focus_original()
panel.close()
check('manual close hides panel', panel.is_open(), false)
wait_until(function()
  local run = latest_run('demo.UiRunApp')
  return run and run.status == 'exit 0' and not run.active
    and panel.log_text(run.id):find('UI_RUN_LATE', 1, true) ~= nil
end, 'NbRun output and exit while panel hidden')
check('manual close does not auto-reopen on output/status/exit', panel.is_open(), false)
check('NbRun hidden panel retains one run', #panel._state().runs, runs_before + 1)
vim.cmd.NbRunLog()
check('NbRunLog reopens hidden panel', panel.is_open(), true)
check('NbRunLog keeps normal 10-row height', vim.api.nvim_win_get_height(panel._state().win), 10)
check('NbRunLog preserves focus', vim.api.nvim_get_current_win(), orig_win)
check('NbRunLog reopens one panel window', panel_window_count(), 1)
contains('NbRunLog shows retained output', panel_text(), 'UI_RUN_LATE')
local reopened_win = panel._state().win
vim.cmd.NbRunLog()
check('repeated NbRunLog does not duplicate panel', panel_window_count(), 1)
check('repeated NbRunLog reuses window', panel._state().win, reopened_win)
check('NbRunLog creates no new run', #panel._state().runs, runs_before + 1)
panel.minimize()
check('panel minimized before NbRunLog restore', panel.is_minimized(), true)
vim.cmd.NbRunLog()
check('NbRunLog restores minimized panel', panel.is_minimized(), false)
check('NbRunLog restored height', vim.api.nvim_win_get_height(panel._state().win), 10)
check('NbRunLog restore reuses window', panel._state().win, reopened_win)

-- Panel stop click / Shift+F5: focus, state, retained logs, unrelated sessions -
focus_original()
panel.close()
local function stop_fixture(name, main_class, marker)
  local root, buf = make_project(name, main_class, { dual = true })
  local pid_file = vim.fs.joinpath(tmp, name .. '.pid')
  local jdk = fake_jdk('jdk-' .. name, {
    '#!/bin/sh',
    'echo $$ > ' .. shq(pid_file),
    'printf "' .. marker .. '\\n"',
    'exec sleep 30',
  })
  cfg.maven_jdk = jdk
  cfg.dap.java_path = nil
  return root, buf, pid_file
end

local click_root, click_buf, click_pid_file = stop_fixture('stop-panel-click', 'demo.PanelClickStop', 'PANEL_CLICK_READY')
vim.api.nvim_set_current_buf(click_buf)
focus_original()
local click_unrelated = { id = 301 }
active_session = click_unrelated
local click_continue_before = continue_calls
vim.cmd.NbRun('demo.PanelClickStop')
wait_until(function()
  local run = latest_run('demo.PanelClickStop')
  return run and run.status == 'running'
    and vim.fn.filereadable(click_pid_file) == 1
    and panel.log_text(run.id):find('PANEL_CLICK_READY', 1, true) ~= nil
end, 'panel click stop run running')
local click_run = latest_run('demo.PanelClickStop')
local click_pid = tonumber(vim.fn.readfile(click_pid_file)[1])
local click_win = panel._state().win
check('panel click stop panel open', panel.is_open(), true)
check('panel click stop source focus before', vim.api.nvim_get_current_win(), orig_win)
notes = {}
_G.netbeans_lsp_run_panel_winbar_click(3, 1, 'l', '')
wait_until(function()
  return click_run.status == 'terminated' and not click_run.active
end, 'panel click stop terminated')
wait_until(function()
  local ok, ret = pcall(vim.uv.kill, click_pid, 0)
  return not (ok and (ret == 0 or ret == true))
end, 'panel click stop process gone')
check('panel click stop preserves source focus', vim.api.nvim_get_current_win(), orig_win)
check('panel click stop keeps panel open', panel.is_open(), true)
check('panel click stop keeps window', panel._state().win, click_win)
check('panel click stop keeps expanded state', panel.is_minimized(), false)
contains('panel click stop retains logs', panel.log_text(click_run.id), 'PANEL_CLICK_READY')
check('panel click stop preserves unrelated session', active_session, click_unrelated)
check('panel click stop does not continue unrelated session', continue_calls, click_continue_before)
check_true('panel click stop reports direct stop', has_note('Stopped 1 direct application launch'))

focus_original()
panel.close()
local hidden_root, hidden_buf, hidden_pid_file = stop_fixture('stop-hidden-key', 'demo.HiddenStopKey', 'HIDDEN_STOP_READY')
vim.api.nvim_set_current_buf(hidden_buf)
focus_original()
local hidden_unrelated = { id = 302 }
active_session = hidden_unrelated
local hidden_continue_before = continue_calls
vim.cmd.NbRun('demo.HiddenStopKey')
wait_until(function()
  local run = latest_run('demo.HiddenStopKey')
  return run and run.status == 'running'
    and vim.fn.filereadable(hidden_pid_file) == 1
    and panel.log_text(run.id):find('HIDDEN_STOP_READY', 1, true) ~= nil
end, 'hidden panel stop run running')
local hidden_run = latest_run('demo.HiddenStopKey')
local hidden_pid = tonumber(vim.fn.readfile(hidden_pid_file)[1])
panel.close()
check('hidden stop panel hidden before key', panel.is_open(), false)
focus_original()
vim.api.nvim_set_current_buf(hidden_buf)
notes = {}
press_current('<S-F5>')
wait_until(function()
  return hidden_run.status == 'terminated' and not hidden_run.active
end, 'hidden panel Shift+F5 terminated')
wait_until(function()
  local ok, ret = pcall(vim.uv.kill, hidden_pid, 0)
  return not (ok and (ret == 0 or ret == true))
end, 'hidden panel Shift+F5 process gone')
check('hidden panel Shift+F5 keeps panel hidden', panel.is_open(), false)
check('hidden panel Shift+F5 preserves source focus', vim.api.nvim_get_current_win(), orig_win)
check('hidden panel Shift+F5 keeps source buffer', vim.api.nvim_get_current_buf(), hidden_buf)
contains('hidden panel Shift+F5 retains logs', panel.log_text(hidden_run.id), 'HIDDEN_STOP_READY')
check('hidden panel Shift+F5 preserves unrelated session', active_session, hidden_unrelated)
check('hidden panel Shift+F5 does not continue unrelated session', continue_calls, hidden_continue_before)
check_true('hidden panel Shift+F5 reports direct stop', has_note('Stopped 1 direct application launch'))

focus_original()
local min_root, min_buf, min_pid_file = stop_fixture('stop-minimized-key', 'demo.MinimizedStopKey', 'MINIMIZED_STOP_READY')
vim.api.nvim_set_current_buf(min_buf)
focus_original()
local min_unrelated = { id = 303 }
active_session = min_unrelated
local min_continue_before = continue_calls
vim.cmd.NbRun('demo.MinimizedStopKey')
wait_until(function()
  local run = latest_run('demo.MinimizedStopKey')
  return run and run.status == 'running'
    and vim.fn.filereadable(min_pid_file) == 1
    and panel.log_text(run.id):find('MINIMIZED_STOP_READY', 1, true) ~= nil
end, 'minimized panel stop run running')
local min_run = latest_run('demo.MinimizedStopKey')
local min_pid = tonumber(vim.fn.readfile(min_pid_file)[1])
panel.minimize()
check('minimized stop panel minimized', panel.is_minimized(), true)
check('minimized stop keeps one status row', vim.api.nvim_win_get_height(panel._state().win), 1)
check('minimized stop preserves source focus before', vim.api.nvim_get_current_win(), orig_win)
local min_panel_buf = panel._state().buf
local min_panel_stop = vim.api.nvim_buf_call(min_panel_buf, function()
  return vim.fn.maparg('<S-F5>', 'n', false, true).callback
end)
check('minimized panel buffer exposes Shift+F5 mapping', type(min_panel_stop), 'function')
if type(min_panel_stop) == 'function' then
  min_panel_stop()
end
wait_until(function()
  return min_run.status == 'terminated' and not min_run.active
end, 'minimized panel Shift+F5 terminated')
wait_until(function()
  local ok, ret = pcall(vim.uv.kill, min_pid, 0)
  return not (ok and (ret == 0 or ret == true))
end, 'minimized panel Shift+F5 process gone')
check('minimized panel Shift+F5 keeps minimized state', panel.is_minimized(), true)
check('minimized panel Shift+F5 keeps one status row after', vim.api.nvim_win_get_height(panel._state().win), 1)
check('minimized panel Shift+F5 preserves source focus', vim.api.nvim_get_current_win(), orig_win)
contains('minimized panel Shift+F5 keeps stop control', vim.wo[panel._state().win].winbar, '[■ Stop]')
contains('minimized panel Shift+F5 retains logs', panel.log_text(min_run.id), 'MINIMIZED_STOP_READY')
check('minimized panel Shift+F5 preserves unrelated session', active_session, min_unrelated)
check('minimized panel Shift+F5 does not continue unrelated session', continue_calls, min_continue_before)
active_session = nil
panel.close()
focus_original()

-- Scoped direct-run stop command -------------------------------------------------
local stop_a_root, stop_a_buf = make_project('stop-a', 'demo.StopA', { dual = true })
local stop_a_pid_file = vim.fs.joinpath(tmp, 'stop-a.pid')
local stop_a_jdk = fake_jdk('jdk-stop-a', {
  '#!/bin/sh',
  'echo $$ > ' .. shq(stop_a_pid_file),
  'printf "STOP_A_READY\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = stop_a_jdk
vim.api.nvim_set_current_buf(stop_a_buf)
vim.cmd.NbRun('demo.StopA')
wait_until(function()
  local run = latest_run('demo.StopA')
  return run and run.status == 'running'
    and vim.fn.filereadable(stop_a_pid_file) == 1
    and panel_text():find('STOP_A_READY', 1, true) ~= nil
end, 'stop A running')
local stop_a_run = latest_run('demo.StopA')
local stop_a_pid = tonumber(vim.fn.readfile(stop_a_pid_file)[1])

local stop_b_root, stop_b_buf = make_project('stop-b', 'demo.StopB', { dual = true })
local stop_b_pid_file = vim.fs.joinpath(tmp, 'stop-b.pid')
local stop_b_jdk = fake_jdk('jdk-stop-b', {
  '#!/bin/sh',
  'echo $$ > ' .. shq(stop_b_pid_file),
  'printf "STOP_B_READY\\n"',
  'exec sleep 30',
})
cfg.maven_jdk = stop_b_jdk
vim.api.nvim_set_current_buf(stop_b_buf)
vim.cmd.NbRun('demo.StopB')
wait_until(function()
  local run = latest_run('demo.StopB')
  return run and run.status == 'running'
    and vim.fn.filereadable(stop_b_pid_file) == 1
    and panel_text():find('STOP_B_READY', 1, true) ~= nil
end, 'stop B running')
local stop_b_run = latest_run('demo.StopB')
local stop_b_pid = tonumber(vim.fn.readfile(stop_b_pid_file)[1])
local unrelated_session = { id = 88 }
active_session = unrelated_session
local continue_before_stop = continue_calls
notes = {}
vim.cmd.NbStop()
wait_until(function()
  return stop_b_run.status == 'terminated' and not stop_b_run.active
end, 'NbStop stops current direct run')
wait_until(function()
  local ok, ret = pcall(vim.uv.kill, stop_b_pid, 0)
  return not (ok and (ret == 0 or ret == true))
end, 'NbStop process gone')
check('NbStop leaves earlier direct run active', stop_a_run.active, true)
check('NbStop leaves earlier direct process alive', (function()
  local ok, ret = pcall(vim.uv.kill, stop_a_pid, 0)
  return ok and (ret == 0 or ret == true)
end)(), true)
check('NbStop preserves unrelated dap session', active_session, unrelated_session)
check('NbStop does not continue unrelated session', continue_calls, continue_before_stop)
check_true('NbStop reports stopped run', has_note('Stopped 1 direct application launch'))
notes = {}
vim.cmd.NbRunStop(tostring(stop_a_run.id))
wait_until(function()
  return stop_a_run.status == 'terminated' and not stop_a_run.active
end, 'NbRunStop stops explicit run id')
wait_until(function()
  local ok, ret = pcall(vim.uv.kill, stop_a_pid, 0)
  return not (ok and (ret == 0 or ret == true))
end, 'NbRunStop process gone')
check_true('NbRunStop reports stopped explicit run', has_note('Stopped 1 direct application launch'))
active_session = nil

-- Preset Shift+F5: preserve existing user mapping and clean up owned mappings --
focus_original()
panel.close()
local preserved_path = vim.fs.joinpath(tmp, 'preserve-shift-f5', 'Preserved.java')
write(preserved_path, { 'class Preserved {}' })
local preserved_buf = load_java(preserved_path)
local user_stop_callback = function() end
vim.keymap.set('n', '<S-F5>', user_stop_callback, { buffer = preserved_buf, desc = 'User stop' })
dap_int.setup(cfg)
vim.api.nvim_set_current_buf(preserved_buf)
check(
  'preset keeps existing user Shift+F5 mapping',
  vim.fn.maparg('<S-F5>', 'n', false, true).callback,
  user_stop_callback
)
check(
  'preset still installs F5 beside preserved Shift+F5',
  type(vim.fn.maparg('<F5>', 'n', false, true).callback),
  'function'
)
vim.api.nvim_set_current_buf(ui_buf)
check(
  'preset installs Shift+F5 on Java buffer without user mapping',
  type(vim.fn.maparg('<S-F5>', 'n', false, true).callback),
  'function'
)

-- Disabled features: F5 absent, NbDebug/NbRun refuse without opening panel -----
focus_original()
panel.close()
local cfg_no_preset = config.resolve(vim.tbl_extend('force', base_cfg, {
  dap = { enabled = true, preset = false },
}))
dap_int.setup(cfg_no_preset)
vim.api.nvim_set_current_buf(ui_buf)
check('preset=false removes F5 mapping', (vim.fn.maparg('<F5>', 'n', false, true).callback), nil)
check('preset=false removes Shift+F5 mapping', (vim.fn.maparg('<S-F5>', 'n', false, true).callback), nil)
check('preset=false removes F9 mapping', (vim.fn.maparg('<F9>', 'n', false, true).callback), nil)
vim.api.nvim_set_current_buf(preserved_buf)
check(
  'preset=false preserves user Shift+F5 mapping',
  vim.fn.maparg('<S-F5>', 'n', false, true).callback,
  user_stop_callback
)

local cfg_disabled = config.resolve(vim.tbl_extend('force', base_cfg, {
  dap = { enabled = false, preset = true },
}))
dap_int.setup(cfg_disabled)
vim.api.nvim_set_current_buf(ui_buf)
check('disabled dap keeps F5 unmapped', (vim.fn.maparg('<F5>', 'n', false, true).callback), nil)
check('disabled dap keeps Shift+F5 unmapped', (vim.fn.maparg('<S-F5>', 'n', false, true).callback), nil)
vim.api.nvim_set_current_buf(preserved_buf)
check(
  'disabled dap preserves user Shift+F5 mapping',
  vim.fn.maparg('<S-F5>', 'n', false, true).callback,
  user_stop_callback
)
vim.api.nvim_set_current_buf(ui_buf)
runs_before = #panel._state().runs
notes = {}
pcall(vim.cmd.NbDebug)
pcall(vim.cmd.NbRun)
check('disabled dap NbDebug/NbRun open no panel', panel.is_open(), false)
check('disabled dap NbDebug/NbRun create no run', #panel._state().runs, runs_before)
check_true('disabled dap notifies unavailability', has_note('dap integration unavailable') or has_note('enable dap'))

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
