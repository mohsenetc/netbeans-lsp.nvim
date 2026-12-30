--- Optional nvim-dap integration (Milestone 4).
---
--- Debugging uses the NetBeans bundle's own DAP server ("java+" adapter,
--- verified live against NetBeans 32.0.1): the language server and debug
--- adapter run in one nbcode process
--- (`--start-java-language-server=listen:<port>` plus
--- `--start-java-debug-adapter-server=listen:0`, debug port printed on
--- stdout). This only activates when the dap feature is enabled and
--- nvim-dap is installed; otherwise the plugin keeps the stdio transport.
---
--- :NbRun / :NbDebug launch a main class, :NbTest launches one JUnit test
--- through the JUnit Platform Console Launcher (the project's test
--- classpath must provide junit-platform-console). All build execution is
--- trust-gated like the Maven/Gradle integrations.

local M = {}

local root_mod = require('netbeans_lsp.root')
local activation = require('netbeans_lsp.activation')

local active_cfg = nil
local installed_adapter = nil
local sessions = {} ---@type table[] {ls_port, debug_port, job, root_dir}

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
end

local function is_file(path)
  local stat = type(path) == 'string' and vim.uv.fs_stat(path) or nil
  return stat ~= nil and stat.type == 'file'
end

local function is_executable(path)
  return type(path) == 'string' and path ~= '' and vim.fn.executable(path) == 1
end

local function canonical(path)
  return activation.canonical(path)
end

--- Whether socket-mode transport (needed by the NetBeans DAP adapter)
--- should be used for a resolved configuration.
--- @param cfg table|nil
--- @return boolean
function M.socket_enabled(cfg)
  if vim.fn.has('win32') == 1 then
    return false
  end
  if cfg == nil or type(cfg.features) ~= 'table' or cfg.features.dap ~= true then
    return false
  end
  if type(cfg.dap) == 'table' and cfg.dap.enabled == false then
    return false
  end
  local ok = pcall(require, 'dap')
  return ok
end

--- Latest registered debug adapter port, if any socket session is live.
--- @return integer|nil
function M.debug_port()
  for i = #sessions, 1, -1 do
    if sessions[i].debug_port ~= nil then
      return sessions[i].debug_port
    end
  end
  return nil
end

--- Live socket session for a project root (matching canonical root_dir).
--- @param root string
--- @return table|nil record
function M.find_session(root)
  if type(root) ~= 'string' or root == '' then
    return nil
  end
  local target = canonical(root)
  for i = #sessions, 1, -1 do
    local record = sessions[i]
    if record.root_dir ~= nil and canonical(record.root_dir) == target then
      return record
    end
  end
  return nil
end

--- Debug adapter port for a project root's live session.
--- @param root string|nil (nil -> latest session)
--- @return integer|nil
function M.session_port_for(root)
  local record = root ~= nil and M.find_session(root) or nil
  if record ~= nil then
    return record.debug_port
  end
  if root ~= nil then
    return nil
  end
  return M.debug_port()
end

--- Test/support accessor for registered socket sessions.
--- @return table[]
function M._sessions()
  return sessions
end

local function unregister(record)
  for i = #sessions, 1, -1 do
    if sessions[i] == record then
      table.remove(sessions, i)
    end
  end
end

local function free_port()
  local server = vim.uv.new_tcp()
  if server == nil then
    return nil
  end
  local ok = server:bind('127.0.0.1', 0)
  if not ok then
    server:close()
    return nil
  end
  local port = server:getsockname().port
  server:close()
  return port
end

--- Start the NetBeans process over socket transports and return an LSP
--- RPC client for it, or nil (caller falls back to stdio).
--- @param session table state session (userdir, stderr_log, root_dir?)
--- @param launcher string nbcode executable
--- @param jdk_home string|nil
--- @param dispatchers table
--- @param config table launch config (cmd_cwd/root_dir/cmd_env)
--- @return table|nil rpc
--- @return string|nil err
function M.socket_rpc(session, launcher, jdk_home, dispatchers, config, rpc_opts)
  rpc_opts = rpc_opts or {}
  local ls_port = free_port()
  if ls_port == nil then
    return nil, 'could not allocate a local port for the NetBeans socket LSP'
  end
  local cmd = {
    launcher,
    '--nogui',
    '--nosplash',
    '-J-Dorg.netbeans.CLIHandler.server=false',
    '--modules',
    '--direct-disable',
    'org.netbeans.modules.nbcode.integration.java',
    '--start-java-language-server=listen:' .. ls_port,
    '--start-java-debug-adapter-server=listen:0',
    '--userdir',
    session.userdir,
  }
  if jdk_home then
    vim.list_extend(cmd, { '--jdkhome', jdk_home })
  end
  session.server_cmd = cmd
  local spawn_cmd = cmd
  if vim.fn.has('win32') == 0 then
    spawn_cmd = {
      '/bin/sh',
      '-c',
      'log=$1; shift; exec "$@" 2>>"$log"',
      'nb-lsp',
      session.stderr_log,
    }
    vim.list_extend(spawn_cmd, cmd)
  end
  local record = {
    ls_port = ls_port,
    debug_port = nil,
    job = nil,
    root_dir = config.root_dir or session.root_dir,
    exit_code = nil,
    exit_signal = nil,
    forced = false,
  }
  local stdout_buf = ''
  local got_listen = false
  -- Spawn detached (own session/process group) via libuv so cleanup can
  -- signal the whole group: the nbcode launcher forks the JVM, and
  -- killing only the launcher pid would orphan it (keeping ports and
  -- the userdir busy).
  -- Merge inherited environment with cmd_env overrides (stdio semantics).
  local merged_env = vim.fn.environ()
  if type(config.cmd_env) == 'table' then
    for k, v in pairs(config.cmd_env) do
      merged_env[tostring(k)] = tostring(v)
    end
  end
  local env_list = {}
  for k, v in pairs(merged_env) do
    env_list[#env_list + 1] = tostring(k) .. '=' .. tostring(v)
  end
  local stdout_pipe = vim.uv.new_pipe(false)
  local handle ---@type uv_process_t|nil (declared before spawn so the exit callback closes the real handle)
  handle = vim.uv.spawn(spawn_cmd[1], {
    args = vim.list_slice(spawn_cmd, 2),
    cwd = config.cmd_cwd or config.root_dir,
    env = env_list,
    detached = true,
    stdio = { nil, stdout_pipe, nil },
  }, function(code, signal)
    record.exit_code = code
    record.exit_signal = signal
    unregister(record)
    if not stdout_pipe:is_closing() then
      stdout_pipe:close()
    end
    if handle ~= nil and not handle:is_closing() then
      handle:close()
    end
  end)
  if handle == nil then
    if not stdout_pipe:is_closing() then
      stdout_pipe:close()
    end
    return nil, 'failed to spawn NetBeans socket LSP process'
  end
  stdout_pipe:read_start(function(_, data)
    if data == nil then
      return
    end
    stdout_buf = stdout_buf .. data
    local dbg = stdout_buf:match('Java Debug Server Adapter listening at port (%d+)')
    if dbg then
      record.debug_port = tonumber(dbg)
      session.debug_port = record.debug_port
    end
    if stdout_buf:find('Java Language Server listening at port', 1, true) ~= nil then
      got_listen = true
    end
  end)
  record.job = handle
  local pid = handle.get_pid and handle:get_pid() or handle.pid
  session.job_pid = pid
  sessions[#sessions + 1] = record
  local function kill_group(sig)
    local ok = pid ~= nil and pcall(vim.uv.kill, -pid, sig)
    if not ok and pid ~= nil then
      pcall(vim.uv.kill, pid, sig)
    end
  end
  record.kill_group = kill_group
  local function group_alive()
    if pid == nil then
      return false
    end
    -- Only ESRCH confirms absence. Any other probe outcome (EPERM,
    -- unexpected errors) is treated as still alive so callers fall back
    -- to a fresh userdir instead of reusing one under a possible orphan.
    local ok, ret, err = pcall(vim.uv.kill, -pid, 0)
    if not ok then
      return true
    end
    if ret == 0 or ret == true then
      return true
    end
    local err_text = tostring(err or ret or '')
    if err_text:find('ESRCH', 1, true) ~= nil then
      return false
    end
    return true
  end
  -- Stop the process group (even if the leader already exited but a
  -- forked child lives on in the group) and wait until the group is
  -- gone before returning, so a stdio fallback never reuses the userdir
  -- under a live writer. Returns whether the group is confirmed gone.
  local function cleanup()
    unregister(record)
    if group_alive() then
      kill_group('sigterm')
      vim.wait(3000, function()
        return not group_alive()
      end, 50)
    end
    if group_alive() then
      kill_group('sigkill')
      vim.wait(3000, function()
        return not group_alive()
      end, 50)
    end
    return not group_alive()
  end
  -- When cleanup cannot confirm the group is gone, mint a fresh session
  -- userdir so the stdio fallback never shares it with a possible orphan.
  local function ensure_safe_userdir()
    if group_alive() then
      local fresh = require('netbeans_lsp.state').session_paths(session.root or config.root_dir or config.cmd_cwd)
      session.dir = fresh.dir
      session.userdir = fresh.userdir
      session.logs_dir = fresh.logs_dir
      session.stderr_log = fresh.stderr_log
      session.output_log = fresh.output_log
      session.messages_log = fresh.messages_log
      return false
    end
    return true
  end
  local ready = vim.wait(rpc_opts.startup_timeout or 30000, function()
    return got_listen
  end, 100)
  if not ready then
    local gone = cleanup()
    local safe = ensure_safe_userdir()
    return nil,
      ('timed out waiting for NetBeans socket LSP to listen (see %s)%s'):format(
        tostring(session.stderr_log),
        safe and '' or '; a child process may still be running, using a fresh userdir for fallback'
      )
  end
  -- Debug port line usually arrives with the listen line; give it a brief
  -- grace period, but the LSP can work even without it.
  vim.wait(5000, function()
    return record.debug_port ~= nil
  end, 100)
  if record.debug_port == nil then
    notify(
      'NetBeans debug adapter port not reported; debugging unavailable for this session (LSP continues over socket)',
      vim.log.levels.WARN
    )
  end
  -- TransportConnect synthesizes on_exit(0,0) on socket closure; forward
  -- the *process* exit instead so a killed/crashed JVM is never reported
  -- as a clean writer exit. A forced terminate (process still running)
  -- is reported as SIGKILL even if the JVM exits 0 on SIGTERM.
  local original_on_exit = dispatchers.on_exit
  dispatchers.on_exit = function(code, signal)
    local function finish()
      local jcode, jsig = record.exit_code, record.exit_signal
      if record.forced and (jcode == nil or jcode == 0) then
        jcode, jsig = 137, 9
      end
      unregister(record)
      if type(original_on_exit) == 'function' then
        return original_on_exit(jcode ~= nil and jcode or code, jsig ~= nil and jsig or signal)
      end
    end
    if record.exit_code ~= nil then
      finish()
    elseif vim.in_fast_event() then
      -- Socket closure arrives in a libuv fast callback where vim.wait is
      -- illegal; the process exit callback lands imminently, so defer.
      vim.schedule(function()
        if record.exit_code == nil then
          cleanup()
        end
        finish()
      end)
    else
      cleanup()
      finish()
    end
  end
  local rpc_factory = vim.lsp.rpc.connect('127.0.0.1', ls_port)
  local rpc = rpc_factory(dispatchers, config)
  if rpc == nil then
    local gone = cleanup()
    if not gone then
      ensure_safe_userdir()
    end
    return nil, 'failed to connect to NetBeans socket LSP on port ' .. ls_port
  end
  local original_terminate = rpc.terminate
  rpc.terminate = function(...)
    if record.exit_code == nil then
      record.forced = true
    end
    cleanup()
    if type(original_terminate) == 'function' then
      return original_terminate(...)
    end
  end
  session.transport = 'socket'
  return rpc
end

--- Parse package + top-level type ('main' preferred) from source lines.
--- @param lines string[]
--- @return string|nil fqcn
--- @return integer|nil type_line 1-based
function M._parse_main_class(lines)
  local package_name = nil
  local types = {}
  local main_at = nil
  for i, line in ipairs(lines) do
    if package_name == nil then
      package_name = line:match('^%s*package%s+([%w._]+)%s*;')
    end
    local type_name = line:match('%f[%w]class%s+([%w_$]+)') or line:match('%f[%w]record%s+([%w_$]+)')
      or line:match('%f[%w]enum%s+([%w_$]+)') or line:match('%f[%w]interface%s+([%w_$]+)')
    if type_name ~= nil then
      types[#types + 1] = { name = type_name, line = i }
    end
    if main_at == nil and line:find('static%s+void%s+main%s*%(', 1, false) ~= nil then
      main_at = i
    end
  end
  if #types == 0 then
    return nil, nil
  end
  local chosen = types[1]
  if main_at ~= nil then
    for _, t in ipairs(types) do
      if t.line <= main_at then
        chosen = t
      end
    end
  end
  local fqcn = package_name and (package_name .. '.' .. chosen.name) or chosen.name
  return fqcn, chosen.line
end

local TEST_METHOD_KEYWORDS = {
  ['if'] = true,
  ['for'] = true,
  ['while'] = true,
  ['switch'] = true,
  ['catch'] = true,
  ['return'] = true,
  ['new'] = true,
}

--- Detect JUnit test target at a cursor line (1-based).
--- @param lines string[]
--- @param cursor_line integer
--- @return {class: string, method: string|nil}|nil
function M._parse_test(lines, cursor_line)
  local fqcn = M._parse_main_class(lines)
  if fqcn == nil then
    return nil
  end
  local tests = {}
  local pending_test = false
  for i, line in ipairs(lines) do
    if line:find('@Test', 1, true) ~= nil then
      pending_test = true
    elseif pending_test then
      local name = line:match('[%w_%$<>%.%[%]]+%s+([%w_$]+)%s*%(')
      if name ~= nil and not TEST_METHOD_KEYWORDS[name] and line:find('class', 1, true) == nil then
        tests[#tests + 1] = { method = name, line = i }
        pending_test = false
      end
    end
  end
  local method = nil
  for _, t in ipairs(tests) do
    if t.line <= cursor_line then
      method = t.method
    end
  end
  if method == nil and #tests > 0 and cursor_line < tests[1].line then
    method = nil
  end
  return { class = fqcn, method = method }
end

--- Main class for a buffer (current buffer's top-level type with main()).
--- @param bufnr integer|nil
--- @return string|nil
function M.main_class_for_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  return M._parse_main_class(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
end

--- Test target for a buffer/cursor.
--- @param bufnr integer|nil
--- @param cursor integer[]|nil {line(1-based), col}
--- @return {class: string, method: string|nil}|nil
function M.test_for_buffer(bufnr, cursor)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  cursor = cursor or vim.api.nvim_win_get_cursor(0)
  return M._parse_test(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), cursor[1] or 1)
end

local function dedupe_paths(paths)
  local seen, out = {}, {}
  for _, path in ipairs(paths) do
    if type(path) == 'string' and path ~= '' and not seen[path] then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  return out
end

local function output_dirs(root, test)
  local dirs = {}
  local candidates = {}
  if is_file(vim.fs.joinpath(root, 'pom.xml')) then
    candidates[#candidates + 1] = vim.fs.joinpath(root, 'target', 'classes')
    if test then
      candidates[#candidates + 1] = vim.fs.joinpath(root, 'target', 'test-classes')
    end
  else
    candidates[#candidates + 1] = vim.fs.joinpath(root, 'build', 'classes', 'java', 'main')
    candidates[#candidates + 1] = vim.fs.joinpath(root, 'build', 'resources', 'main')
    if test then
      candidates[#candidates + 1] = vim.fs.joinpath(root, 'build', 'classes', 'java', 'test')
      candidates[#candidates + 1] = vim.fs.joinpath(root, 'build', 'resources', 'test')
    end
  end
  for _, dir in ipairs(candidates) do
    local stat = vim.uv.fs_stat(dir)
    if stat ~= nil and stat.type == 'directory' then
      dirs[#dirs + 1] = dir
    end
  end
  return dirs
end

local function is_maven_root(root)
  return is_file(vim.fs.joinpath(root, 'pom.xml'))
end

local function is_gradle_root(root)
  return is_file(vim.fs.joinpath(root, 'build.gradle'))
    or is_file(vim.fs.joinpath(root, 'build.gradle.kts'))
    or is_file(vim.fs.joinpath(root, 'settings.gradle'))
    or is_file(vim.fs.joinpath(root, 'settings.gradle.kts'))
end

local function output_tail(text, limit)
  text = text or ''
  limit = limit or 2000
  if #text <= limit then
    return text
  end
  return text:sub(-limit)
end

--- Maven classpath command (pure; for tests).
function M._maven_classpath_cmd(exe, root, outfile, test)
  local cmd = { exe, '-q', 'dependency:build-classpath', '-Dmdep.outputFile=' .. outfile }
  if test then
    cmd[#cmd + 1] = '-DincludeScope=test'
  end
  return cmd
end

--- Gradle init script (pure; for tests). Lives outside the project and
--- only registers a printing task; no project files are modified.
function M._gradle_init_script()
  return [[
gradle.allprojects { p ->
  p.tasks.register('nbLspPrintClasspath') {
    doLast {
      def ss = p.extensions.getByType(JavaPluginExtension).sourceSets
      def cls = p.project.hasProperty('nbLspTest') ? ss.test.runtimeClasspath : ss.main.runtimeClasspath
      println('NB_CLASSPATH:' + cls.files.join(File.pathSeparator))
    }
  }
}
]]
end

--- Live resolved configuration, or nil when setup changed / dap disabled.
--- Re-read at every step so revocations or re-setup abort the launch.
--- When `expected` is given, the current options table must be identical
--- to it (a re-setup replaces the table), not merely still dap-enabled.
local function live_cfg(expected)
  local plugin = require('netbeans_lsp')
  local cfg = (plugin.config and plugin.config.options) or active_cfg
  if cfg == nil then
    return nil
  end
  if expected ~= nil and cfg ~= expected then
    return nil
  end
  if not M.socket_enabled(cfg) then
    return nil
  end
  return cfg
end

local function result_text(result)
  return (result and result.stdout or '') .. (result and result.stderr or '')
end

--- Run a Maven goal through the shared Maven invocation preparation and
--- trust gate (real wrapper resolution, checksum/descriptor owners,
--- inherited .mvn config, configured executable/JDK).
--- @param cfg table
--- @param root string
--- @param goals string[]
--- @param done fun(ok: boolean, result: table|string)
local function run_maven_goal(cfg, root, goals, done)
  local maven_int = require('netbeans_lsp.integrations.maven')
  local project = maven_int.resolve_project(root)
  local pom_xml = project and project.pom_xml or vim.fs.joinpath(root, 'pom.xml')
  local goal_args = maven_int.build_goal_args(pom_xml, goals)
  -- Prepare without JDK/launcher resolution or managed downloads, gate
  -- on the shared invocation trust policy, and only then resolve the
  -- JDK/launcher (a denied owner must not trigger JDK callbacks/probes).
  local invocation_opts = { project = project, ensure_managed = false }
  local prepared, err = maven_int.prepare_invocation('mvn', goal_args, root, cfg, invocation_opts)
  if not prepared then
    done(false, tostring(err))
    return
  end
  maven_int.gate_invocation_trust(prepared, cfg, function()
    local live = live_cfg(cfg)
    if live == nil then
      done(false, 'nb-lsp dap configuration changed; aborting')
      return
    end
    local invocation, ferr = maven_int.finish_invocation(prepared, live, { jdk_opts = { ensure = false } })
    if not invocation then
      done(false, tostring(ferr))
      return
    end
    if live_cfg(cfg) == nil then
      done(false, 'nb-lsp dap configuration changed; aborting')
      return
    end
    local cmd = { invocation.launcher }
    vim.list_extend(cmd, goal_args)
    vim.system(cmd, { cwd = invocation.cwd, text = true }, function(obj)
      vim.schedule(function()
        done(obj.code == 0, obj)
      end)
    end)
  end, function()
    done(false, 'project not trusted')
  end)
end

--- Run a Gradle task through the shared Gradle invocation preparation
--- and trust roots (wrapper compatibility, configured executable/JDK).
--- @param cfg table
--- @param root string
--- @param args string[]
--- @param done fun(ok: boolean, result: table|string)
local function run_gradle_task(cfg, root, args, done)
  local gradle_int = require('netbeans_lsp.integrations.gradle')
  -- Mirror the Gradle runner: prepare (no JDK resolution/probe), gate
  -- every computed owner, only then resolve the JDK, then revalidate
  -- all roots + live setup identity before spawning.
  local prepared, perr = gradle_int.prepare_invocation(args, { root = root, cfg = cfg })
  if not prepared then
    done(false, tostring(perr))
    return
  end
  activation.ensure_trusted_roots(prepared.trust_roots, cfg, function(trusted)
    if not trusted then
      done(false, 'project not trusted')
      return
    end
    local live = live_cfg(cfg)
    if live == nil then
      done(false, 'nb-lsp dap configuration changed; aborting')
      return
    end
    local invocation, err = gradle_int.resolve_prepared(prepared, { cfg = live })
    if not invocation then
      done(false, tostring(err))
      return
    end
    activation.ensure_trusted_roots(invocation.trust_roots, live, function(trusted2)
      if not trusted2 then
        done(false, 'project not trusted')
        return
      end
      if live_cfg(cfg) == nil then
        done(false, 'nb-lsp dap configuration changed; aborting')
        return
      end
      local cmd = { invocation.executable }
      vim.list_extend(cmd, invocation.args)
      vim.system(cmd, { cwd = invocation.cwd, env = invocation.env, text = true }, function(obj)
        vim.schedule(function()
          done(obj.code == 0, obj)
        end)
      end)
    end)
  end)
end

local function run_build_step(cfg, root, kind, goals, done)
  if kind == 'maven' then
    run_maven_goal(cfg, root, goals, done)
  elseif kind == 'gradle' then
    run_gradle_task(cfg, root, goals, done)
  else
    done(true, { code = 0, stdout = '', stderr = '' })
  end
end

--- Build the nvim-dap launch configuration for a resolved target.
--- @param cfg table
--- @param root string
--- @param target table {main_class = string, args = string|nil, label = string, no_debug = boolean|nil}
--- @param classpath string[]
--- @return table
function M.build_config(cfg, root, target, classpath)
  return {
    type = 'java+',
    request = 'launch',
    name = 'nb-lsp: ' .. (target.label or target.main_class),
    mainClass = target.main_class,
    classPaths = classpath,
    cwd = root,
    args = target.args,
    noDebug = target.no_debug == true or nil,
    stopOnEntry = type(cfg.dap) == 'table' and cfg.dap.stop_on_entry == true or false,
    console = 'internalConsole',
  }
end

local debuggee_outputs = {}

--- Captured stdout of a spawned JUnit debuggee (attach flow), for tests.
--- @param root string
--- @return string
function M.debuggee_output(root)
  local lines = debuggee_outputs[canonical(root)] or {}
  return table.concat(lines, '\n')
end

local function debuggee_java(cfg)
  if type(cfg.dap) == 'table' and type(cfg.dap.java_path) == 'string' and cfg.dap.java_path ~= '' then
    return vim.fn.expand(cfg.dap.java_path)
  end
  local plugin = require('netbeans_lsp')
  local home = plugin.config and plugin.config.jdk_home or vim.env.JAVA_HOME
  if type(home) == 'string' and home ~= '' then
    return vim.fs.joinpath(home, 'bin', 'java')
  end
  return 'java'
end

--- Build the attach configuration for a spawned JUnit debuggee.
--- `cwd` carries the selected project root so the adapter resolver
--- picks that project's session port; the NetBeans attach schema
--- declares port as a string.
--- @param root string
--- @param target table
--- @param port integer
--- @return table
function M.build_attach_config(root, target, port)
  return {
    type = 'java+',
    request = 'attach',
    name = 'nb-lsp: ' .. target.label,
    cwd = root,
    hostName = '127.0.0.1',
    port = tostring(port),
  }
end

--- Register session-scoped cleanup for one spawned JUnit debuggee.
--- Listeners are keyed per launch (root + JDWP port) so overlapping
--- same-root attaches do not replace each other, and only the session
--- matching this launch (attach port + cwd root) triggers the stop. A
--- safety timer reaps the debuggee if its attach fails without any
--- terminated/exited event.
--- @param dap table
--- @param root string
--- @param port integer JDWP port of this launch
--- @param job integer jobstart id (or any jobstop-able handle)
--- @param opts table|nil { timeout_ms = integer|nil }
--- @return string key listener key used
function M._register_debuggee_cleanup(dap, root, port, job, opts)
  opts = opts or {}
  local key = 'nb_lsp_junit_debuggee_' .. canonical(root) .. ':' .. port
  local function is_our_session(session)
    if session == nil or type(session.config) ~= 'table' then
      return false
    end
    local cfg = session.config
    return tostring(cfg.port) == tostring(port)
      and (cfg.cwd == nil or canonical(cfg.cwd) == canonical(root))
  end
  local timer = nil
  local stopped = false
  local function teardown()
    if stopped then
      return
    end
    stopped = true
    pcall(vim.fn.jobstop, job)
    if dap.listeners.after.event_terminated then
      dap.listeners.after.event_terminated[key] = nil
    end
    if dap.listeners.after.event_exited then
      dap.listeners.after.event_exited[key] = nil
    end
    -- vim.defer_fn returns a libuv timer handle (not a Vim timer id):
    -- stop and close it so the callback can never fire after teardown.
    if timer ~= nil and not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    timer = nil
  end
  local function stop_debuggee(session)
    if not is_our_session(session) then
      return
    end
    teardown()
  end
  dap.listeners.after.event_terminated[key] = stop_debuggee
  dap.listeners.after.event_exited[key] = stop_debuggee
  timer = vim.defer_fn(function()
    local alive = vim.fn.jobwait({ job }, 0)[1] == -1
    if not alive then
      teardown()
      return
    end
    local found = false
    for _, sess in pairs(dap.sessions()) do
      if is_our_session(sess) then
        found = true
        break
      end
    end
    if not found then
      teardown()
    end
  end, opts.timeout_ms or 180000)
  return key
end

local function launch(cfg, dap, root, bufnr, opts)
  local test = opts.test == true
  -- Resolve the matching live session BEFORE any compilation when a
  -- debug adapter is involved: without one there is nothing to launch
  -- against. (Plain NbTest surefire runs do not need a session.)
  local needs_session = (not test) or opts.debug == true
  if needs_session then
    local session = M.find_session(root)
    if session == nil or session.debug_port == nil then
      notify(
        ('no live NetBeans debug session for %s; open a Java file in that project first (dap must be enabled)'):format(
          root
        ),
        vim.log.levels.ERROR
      )
      return
    end
  end
  local target, err = nil, nil
  if test then
    local detected = opts.test_class ~= nil and { class = opts.test_class, method = opts.test_method }
      or M.test_for_buffer(bufnr)
    if detected == nil then
      notify('could not determine a JUnit test class from the current buffer', vim.log.levels.ERROR)
      return
    end
    local args
    if detected.method ~= nil then
      args = ('--select-method %s#%s'):format(detected.class, detected.method)
    else
      args = '--select-class ' .. detected.class
    end
    target = {
      main_class = 'org.junit.platform.console.ConsoleLauncher',
      args = opts.args or args,
      label = detected.class .. (detected.method and ('#' .. detected.method) or ''),
      test_class = detected.class,
      no_debug = opts.debug ~= true,
    }
  else
    local main_class = opts.main_class or M.main_class_for_buffer(bufnr)
    if main_class == nil or main_class == '' then
      notify('could not determine a main class from the current buffer', vim.log.levels.ERROR)
      return
    end
    target = {
      main_class = main_class,
      args = opts.args,
      label = main_class,
      no_debug = opts.debug ~= true,
    }
  end
  local kind = is_maven_root(root) and 'maven' or (is_gradle_root(root) and 'gradle' or nil)
  -- Plain test run (no debugging): execute through the build tool's own
  -- test runner under the same gated invocations; no DAP session needed.
  if test and opts.debug ~= true then
    if kind == nil then
      notify('could not determine a build system for running tests', vim.log.levels.ERROR)
      return
    end
    local selector
    if kind == 'maven' then
      local fqcn_method = target.test_class
      if target.label:find('#', 1, true) ~= nil then
        local _, method = target.label:match('^(.+)#([%w_$]+)$')
        fqcn_method = target.test_class .. '#' .. method
      end
      selector = { 'test', '-Dtest=' .. fqcn_method }
    else
      local fqcn_method = target.test_class
      if target.label:find('#', 1, true) ~= nil then
        local _, method = target.label:match('^(.+)#([%w_$]+)$')
        fqcn_method = target.test_class .. '.' .. method
      end
      selector = { 'test', '--tests', fqcn_method }
    end
    notify(('Running test %s...'):format(target.label))
    run_build_step(cfg, root, kind, selector, function(ok, result)
      if opts.on_complete then
        opts.on_complete(ok, result)
      end
      if ok then
        notify(('Test passed: %s'):format(target.label))
      elseif type(result) == 'string' then
        notify(result, vim.log.levels.ERROR)
      else
        notify(
          ('test run failed:\n%s'):format(output_tail(result_text(result))),
          vim.log.levels.ERROR
        )
      end
    end)
    return
  end
  local function finish(classpath)
    local live = live_cfg(cfg)
    if live == nil then
      notify('nb-lsp dap configuration changed; aborting launch', vim.log.levels.ERROR)
      return
    end
    if activation.get_decision(root, live) ~= true and kind ~= nil then
      notify('project trust revoked; aborting launch', vim.log.levels.ERROR)
      return
    end
    local live_session = M.find_session(root)
    if live_session == nil or live_session.debug_port == nil then
      notify('NetBeans debug session for this project ended; aborting launch', vim.log.levels.ERROR)
      return
    end
    if test then
      local has_console = false
      for _, path in ipairs(classpath) do
        if path:find('junit%-platform%-console', 1, false) ~= nil then
          has_console = true
          break
        end
      end
      if not has_console then
        notify(
          'JUnit Platform Console Launcher not found on the test classpath; add org.junit.platform:junit-platform-console (standalone) as a test dependency',
          vim.log.levels.ERROR
        )
        return
      end
    end
    if test then
      -- Debug attach: the NetBeans adapter cannot resolve the JUnit
      -- ConsoleLauncher through its Maven exec launch, so spawn the
      -- debuggee ourselves suspended on JDWP and attach to it.
      local jdwp_port = free_port()
      if jdwp_port == nil then
        notify('could not allocate a JDWP port for the test debuggee', vim.log.levels.ERROR)
        return
      end
      local java_bin = debuggee_java(live)
      debuggee_outputs[canonical(root)] = {}
      local argv = {
        java_bin,
        '-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:' .. jdwp_port,
        '-cp',
        table.concat(classpath, ':'),
        target.main_class,
      }
      for arg in (target.args or ''):gmatch('%S+') do
        argv[#argv + 1] = arg
      end
      local job = vim.fn.jobstart(argv, {
        cwd = root,
        stdout_buffered = false,
        on_stdout = function(_, data)
          for _, line in ipairs(data or {}) do
            debuggee_outputs[canonical(root)][#debuggee_outputs[canonical(root)] + 1] = line
          end
        end,
        on_stderr = function(_, data)
          for _, line in ipairs(data or {}) do
            debuggee_outputs[canonical(root)][#debuggee_outputs[canonical(root)] + 1] = line
          end
        end,
      })
      if type(job) ~= 'number' or job <= 0 then
        notify('failed to spawn JUnit debuggee JVM', vim.log.levels.ERROR)
        return
      end
      M._register_debuggee_cleanup(dap, root, jdwp_port, job)
      dap.run(M.build_attach_config(root, target, jdwp_port))
      notify(('Debugging test %s (attached)...'):format(target.label))
      return
    end
    local config = M.build_config(live, root, target, classpath)
    dap.run(config)
    notify(('Launching %s...'):format(target.label))
  end
  local function resolve_deps()
    local dirs = output_dirs(root, test)
    if kind == 'maven' then
      local outfile = vim.fn.tempname()
      local goals = { 'dependency:build-classpath', '-Dmdep.outputFile=' .. outfile }
      if test then
        goals[#goals + 1] = '-DincludeScope=test'
      end
      run_build_step(cfg, root, kind, goals, function(ok, result)
        if not ok then
          if type(result) == 'string' then
            notify(result, vim.log.levels.ERROR)
          else
            notify(
              ('failed to resolve Maven classpath:\n%s'):format(output_tail(result_text(result))),
              vim.log.levels.ERROR
            )
          end
          return
        end
        local deps = {}
        if is_file(outfile) then
          for entry in (vim.fn.readfile(outfile)[1] or ''):gmatch('[^:]+') do
            deps[#deps + 1] = entry
          end
        end
        finish(dedupe_paths(vim.list_extend(dirs, deps)))
      end)
    elseif kind == 'gradle' then
      local init_script = vim.fn.tempname() .. '.gradle'
      vim.fn.writefile(vim.split(M._gradle_init_script(), '\n', { plain = true }), init_script)
      local args = { '-I', init_script, 'nbLspPrintClasspath' }
      if test then
        args[#args + 1] = '-PnbLspTest=true'
      end
      run_build_step(cfg, root, kind, args, function(ok, result)
        if not ok then
          if type(result) == 'string' then
            notify(result, vim.log.levels.ERROR)
          else
            notify(
              ('failed to resolve Gradle classpath:\n%s'):format(output_tail(result_text(result))),
              vim.log.levels.ERROR
            )
          end
          return
        end
        local deps = {}
        for line in (result.stdout or ''):gmatch('[^\r\n]+') do
          local payload = line:match('^NB_CLASSPATH:(.*)$')
          if payload ~= nil then
            for entry in payload:gmatch('[^:]+') do
              deps[#deps + 1] = entry
            end
          end
        end
        finish(dedupe_paths(vim.list_extend(dirs, deps)))
      end)
    else
      finish(dirs)
    end
  end
  -- Always run the incremental compile lifecycle so stale classes from a
  -- previous launch are never executed.
  if kind ~= nil and opts.compile ~= false then
    local goals
    if kind == 'maven' then
      goals = { test and 'test-compile' or 'compile' }
    elseif test then
      goals = { 'compileTestJava' }
    else
      goals = { 'compileJava' }
    end
    notify('Compiling project before launch...')
    run_build_step(cfg, root, kind, goals, function(ok, result)
      if not ok then
        if type(result) == 'string' then
          notify(result, vim.log.levels.ERROR)
        else
          notify(
            ('compilation failed:\n%s'):format(output_tail(result_text(result))),
            vim.log.levels.ERROR
          )
        end
        return
      end
      resolve_deps()
    end)
  else
    resolve_deps()
  end
end

--- Run or debug a main class / JUnit test via nvim-dap.
--- @param opts table|nil { bufnr, root, main_class, args, test, test_class, test_method, debug }
--- @return boolean started (async trust preflight initiated)
function M.run(opts)
  opts = opts or {}
  local cfg = live_cfg()
  if cfg == nil then
    notify(
      'nvim-dap integration unavailable: install mfussenegger/nvim-dap and enable dap in nb-lsp setup (full profile enables it)',
      vim.log.levels.ERROR
    )
    return false
  end
  local ok_dap, dap = pcall(require, 'dap')
  if not ok_dap then
    notify('nvim-dap is not available', vim.log.levels.ERROR)
    return false
  end
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local root = canonical(opts.root or root_mod.resolve(bufnr).root or vim.uv.cwd())
  activation.ensure_trusted_roots({ root }, cfg, function(trusted)
    if not trusted then
      return
    end
    vim.schedule(function()
      local live = live_cfg(cfg)
      if live == nil then
        notify('nb-lsp dap configuration changed; aborting launch', vim.log.levels.ERROR)
        return
      end
      launch(live, dap, root, bufnr, opts)
    end)
  end)
  return true
end

--- Register the NetBeans "java+" dap adapter (dynamic port from the
--- latest socket session). Inert when the dap feature is disabled or
--- nvim-dap is not installed.
--- @param cfg table|nil resolved setup config (nil clears)
function M.setup(cfg)
  require('netbeans_lsp.debug_keys').setup(cfg)
  active_cfg = (cfg and type(cfg.features) == 'table' and cfg.features.dap == true) and cfg or nil
  if active_cfg == nil then
    return
  end
  local ok, dap = pcall(require, 'dap')
  if not ok or type(dap) ~= 'table' then
    return
  end
  dap.adapters = dap.adapters or {}
  local adapter = function(cb, config)
    local port = M.session_port_for(config and config.cwd or nil)
    if port == nil then
      notify(
        'no live NetBeans debug adapter session for this project (open a Java file in the project with dap enabled so the socket LSP starts)',
        vim.log.levels.WARN
      )
      -- Refuse cleanly instead of connecting to a dead port.
      cb({ type = 'executable', command = 'false', args = {} })
      return
    end
    cb({ type = 'server', host = '127.0.0.1', port = port })
  end
  -- Never silently replace a user-preconfigured adapter: only install
  -- ours where the slot is free (or already ours from an earlier setup).
  if dap.adapters['java+'] == nil or dap.adapters['java+'] == installed_adapter then
    dap.adapters['java+'] = adapter
  end
  if dap.adapters.java == nil or dap.adapters.java == installed_adapter then
    dap.adapters.java = adapter
  end
  installed_adapter = adapter
end

return M
