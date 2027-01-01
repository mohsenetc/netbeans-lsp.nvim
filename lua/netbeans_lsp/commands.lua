--- User commands for installation, status, and server management.

local M = {}

local installer = require('netbeans_lsp.installer')
local config = require('netbeans_lsp.config')
local index = require('netbeans_lsp.index')
local root_mod = require('netbeans_lsp.root')
local state = require('netbeans_lsp.state')
local status = require('netbeans_lsp.status')

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
end

local function current_config()
  local plugin = require('netbeans_lsp')
  if plugin.config and type(plugin.config.options) == 'table' then
    return plugin.config.options, plugin.config
  end
  return config.resolve({}) or {}, plugin.config or {}
end

local function trim_arg(args)
  if type(args) ~= 'table' then
    return nil
  end
  local value = vim.trim(args.args or '')
  if value == '' then
    return nil
  end
  return value
end

--- Re-apply the plugin setup after a managed installation changed, leaving
--- active clients alone. Returns whether clients were running, the refreshed
--- config, and the launcher source that was configured before the refresh.
local function refresh_plugin()
  local plugin = require('netbeans_lsp')
  local had_clients = #vim.lsp.get_clients({ name = 'netbeans' })
  local before_source = plugin.config and plugin.config.launcher_source
  if type(plugin.refresh) == 'function' then
    plugin.refresh()
  end
  return had_clients, plugin.config or {}, before_source
end

local function runtime_suffix(had_clients, refreshed, before_source)
  local notes = {}
  if refreshed.setup_error then
    notes[#notes + 1] = 'NetBeans LSP is not ready yet: ' .. tostring(refreshed.setup_error)
  elseif refreshed.launcher_managed then
    notes[#notes + 1] = ('Selected launcher: %s'):format(tostring(refreshed.launcher or '?'))
  elseif before_source or refreshed.launcher_source then
    notes[#notes + 1] = ('Configured launcher remains %s (%s)'):format(
      tostring(refreshed.launcher_source or before_source),
      tostring(refreshed.launcher or '?')
    )
  end
  if had_clients > 0 then
    notes[#notes + 1] = 'Active NetBeans server keeps running; restart Neovim (or :NbRestart) to switch it.'
  end
  if #notes == 0 then
    return ''
  end
  return '\n' .. table.concat(notes, '\n')
end

local function report_result(result, err, ok_message)
  if err then
    notify(err, vim.log.levels.ERROR)
    return
  end
  local had_clients, refreshed, before_source = refresh_plugin()
  local level = refreshed.setup_error and vim.log.levels.ERROR or vim.log.levels.INFO
  if ok_message then
    notify(ok_message .. runtime_suffix(had_clients, refreshed, before_source), level)
  elseif result then
    local version = result.version or '?'
    local launcher = result.launcher or result.path or '?'
    local message
    if result.up_to_date then
      message = ('Apache NetBeans %s is already installed at %s'):format(version, launcher)
    elseif result.rolled_back then
      message = ('Rolled back to Apache NetBeans %s at %s'):format(version, launcher)
    elseif result.repaired then
      message = ('Repaired Apache NetBeans %s at %s'):format(version, launcher)
    elseif result.healthy then
      message = ('Apache NetBeans %s installation is healthy at %s'):format(version, launcher)
    else
      message = ('Apache NetBeans %s ready at %s'):format(version, launcher)
    end
    notify(message .. runtime_suffix(had_clients, refreshed, before_source), level)
  end
end

function M.install()
  local cfg = current_config()
  local result, err = installer.install_missing(cfg, {})
  if err then
    notify(err, vim.log.levels.ERROR)
    return
  end
  local nb = result and result.netbeans
  local server_jdk = result and result.jdk
  local maven_result
  local maven_err
  local ok_maven_integration, maven_integration = pcall(require, 'netbeans_lsp.integrations.maven')
  if
    ok_maven_integration
    and type(maven_integration.needs_managed_install) == 'function'
    and maven_integration.needs_managed_install(cfg)
  then
    maven_result, maven_err = maven_integration.ensure_managed(cfg, { explicit = true })
  end
  local had_clients, refreshed, before_source = refresh_plugin()
  local level = refreshed.setup_error and vim.log.levels.ERROR or vim.log.levels.INFO
  local lines = {}
  if nb then
    local already = nb.cached and not nb.installed
    lines[#lines + 1] = ('Apache NetBeans %s %s at %s'):format(
      tostring(nb.version or '?'),
      already and 'already installed' or 'installed',
      tostring(nb.launcher or nb.path or '?')
    )
  end
  if server_jdk then
    local already = server_jdk.cached and not server_jdk.installed
    lines[#lines + 1] = ('Server JDK %s %s at %s (%s)'):format(
      tostring(server_jdk.version or server_jdk.major or '?'),
      already and 'already available' or 'installed',
      tostring(server_jdk.home or '?'),
      tostring(server_jdk.source or '?')
    )
  end
  if maven_result then
    local already = maven_result.cached and not maven_result.installed
    lines[#lines + 1] = ('Apache Maven %s %s at %s'):format(
      tostring(maven_result.version or '?'),
      already and 'already available' or 'installed',
      tostring(maven_result.executable or maven_result.path or '?')
    )
  elseif maven_err then
    lines[#lines + 1] = 'Apache Maven installation failed: ' .. tostring(maven_err)
    level = vim.log.levels.ERROR
  end
  if #lines == 0 then
    lines[1] = 'Installation finished.'
  end
  notify(
    table.concat(lines, '\n') .. runtime_suffix(had_clients, refreshed, before_source),
    level
  )
end

function M.cancel()
  local plugin = require('netbeans_lsp')
  if type(plugin.cancel_gradle_jobs) == 'function' then
    plugin.cancel_gradle_jobs()
  end
  installer.cancel()
  notify('Background installation cancellation requested.', vim.log.levels.INFO)
end

local function trust_target(arg)
  local activation = require('netbeans_lsp.activation')
  local raw = vim.trim(arg or '')
  if raw == '' then
    local root_mod = require('netbeans_lsp.root')
    local current = root_mod.resolve(0).root or vim.uv.cwd()
    return activation.resolve_trust_root(current)
  end
  local path = vim.fn.expand(raw)
  local st = vim.uv.fs_stat(path)
  if st and st.type ~= 'directory' then
    path = vim.fs.dirname(path)
  end
  return activation.resolve_explicit_trust_root(path)
end

function M.trust(args)
  local activation = require('netbeans_lsp.activation')
  local path = trust_target(args and args.args)
  local ok, err = activation.set_trust(path, true)
  if not ok then
    notify('could not save trust decision: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  notify('Trusted project: ' .. path)
end

function M.untrust(args)
  local activation = require('netbeans_lsp.activation')
  local path = trust_target(args and args.args)
  local ok, err = activation.set_trust(path, false)
  if not ok then
    notify('could not save trust decision: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  notify('Marked project as not trusted: ' .. path)
end

local function canonical_path(path)
  local activation = require('netbeans_lsp.activation')
  return activation.canonical(path)
end

--- @param client table|nil
--- @return string|nil
local function client_root(client)
  local cfg = client and client.config
  if type(cfg) == 'table' and type(cfg.root_dir) == 'string' and cfg.root_dir ~= '' then
    return canonical_path(cfg.root_dir)
  end
  return nil
end

--- @return table[]
local function running_clients()
  return vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true })
end

--- @param raw string
--- @return string
local function arg_path(raw)
  local path = vim.fn.expand(raw)
  local st = vim.uv.fs_stat(path)
  if st and st.type ~= 'directory' then
    path = vim.fs.dirname(path)
  end
  return path
end

--- Resolve a CLI project path argument, preferring an exact active client root
--- before falling back to build-root rediscovery. This keeps explicit native
--- roots from resolving to an enclosing Maven/Gradle project.
--- @param raw string
--- @param clients table[]|nil
--- @return string
local function resolve_arg_root(raw, clients)
  local path = arg_path(raw)
  local candidate = canonical_path(path)
  for _, client in ipairs(clients or running_clients()) do
    if client_root(client) == candidate then
      return candidate
    end
  end
  local resolved = root_mod.resolve(path).root or path
  return canonical_path(resolved)
end

--- @return string
local function current_target_root()
  local bufnr = vim.api.nvim_get_current_buf()
  local attached = vim.lsp.get_clients({ name = 'netbeans', bufnr = bufnr })[1]
  if attached then
    local root = client_root(attached)
    if root then
      return root
    end
  end
  local resolved = root_mod.resolve(bufnr)
  if resolved.root and resolved.kind and resolved.kind ~= 'git' then
    return canonical_path(resolved.root)
  end
  local clients = running_clients()
  if #clients == 1 then
    local only_root = client_root(clients[1])
    if only_root then
      return only_root
    end
  end
  local cwd_resolved = root_mod.resolve(vim.uv.cwd())
  if cwd_resolved.root and cwd_resolved.kind and cwd_resolved.kind ~= 'git' then
    return canonical_path(cwd_resolved.root)
  end
  return canonical_path(vim.uv.cwd())
end

--- Stop clients and wait until their processes exit (force stopping after the
--- graceful timeout). Client exit releases persistent cache locks.
--- @param clients table[]
--- @param timeout integer|nil
--- @return boolean
local function stop_clients(clients, timeout)
  if #clients == 0 then
    return true
  end
  local ids = {}
  for _, client in ipairs(clients) do
    ids[client.id] = true
    local graceful = type(client.exit_timeout) == 'number' and client.exit_timeout or 3000
    client:stop(graceful)
  end
  local function gone()
    for id in pairs(ids) do
      if vim.lsp.get_client_by_id(id) then
        return false
      end
    end
    return true
  end
  local ok = vim.wait(timeout or 3000, gone, 20)
  if not ok then
    for _, client in ipairs(clients) do
      local live = vim.lsp.get_client_by_id(client.id)
      if live then
        live:stop(true)
      end
    end
    ok = vim.wait(1500, gone, 20)
  end
  return ok
end

--- @param selected table[]
--- @return string[] roots
--- @return integer[] buffers
local function collect_restart_targets(selected)
  local roots = {}
  local seen_roots = {}
  local buffers = {}
  local seen_buffers = {}
  for _, client in ipairs(selected) do
    local root = client_root(client)
    if root and not seen_roots[root] then
      seen_roots[root] = true
      roots[#roots + 1] = root
    end
    for bufnr in pairs(client.attached_buffers or {}) do
      if
        vim.api.nvim_buf_is_valid(bufnr)
        and vim.api.nvim_buf_is_loaded(bufnr)
        and not seen_buffers[bufnr]
      then
        seen_buffers[bufnr] = true
        buffers[#buffers + 1] = bufnr
      end
    end
  end
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      not seen_buffers[bufnr]
      and vim.api.nvim_buf_is_valid(bufnr)
      and vim.api.nvim_buf_is_loaded(bufnr)
      and vim.bo[bufnr].filetype == 'java'
    then
      local resolved = root_mod.resolve(bufnr).root
      if resolved and seen_roots[canonical_path(resolved)] then
        seen_buffers[bufnr] = true
        buffers[#buffers + 1] = bufnr
      end
    end
  end
  table.sort(roots)
  table.sort(buffers)
  return roots, buffers
end

--- Restart project roots in the background and then re-run Java FileType
--- activation so attached buffers reattach through the normal trust/root
--- pipeline. Background clients without Java buffers are started directly.
--- @param cfg table
--- @param roots string[]
--- @param buffers integer[]
local function restore_after_restart(cfg, roots, buffers)
  local plugin = require('netbeans_lsp')
  local remaining = #roots
  local triggered = false
  local function trigger_buffers()
    if triggered then
      return
    end
    triggered = true
    for _, bufnr in ipairs(buffers) do
      if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
        vim.api.nvim_exec_autocmds('FileType', { buffer = bufnr, modeline = false })
      end
    end
  end
  local function schedule_trigger()
    vim.schedule(trigger_buffers)
  end
  if remaining == 0 then
    schedule_trigger()
    return
  end
  for _, root in ipairs(roots) do
    local function done(started, err)
      remaining = remaining - 1
      if not started and err then
        notify(('could not restart project %s: %s'):format(root, tostring(err)), vim.log.levels.WARN)
      end
      if remaining <= 0 then
        schedule_trigger()
      end
    end
    local ok, result = pcall(plugin._start_project_after_preflight, root, cfg, done)
    if not ok then
      remaining = remaining - 1
      notify(('could not restart project %s: %s'):format(root, tostring(result)), vim.log.levels.WARN)
      if remaining <= 0 then
        schedule_trigger()
      end
    end
  end
end

--- @param client table|nil
--- @return boolean
local function client_owns_persistent_cache(client)
  local session = client and state.for_client(client.id)
  return session ~= nil and session.index_mode == 'persistent' and session.index ~= nil
end

--- Reload one project root and its selected local clients. A local isolated
--- client does not own the persistent cache (another process may hold it), so
--- clear is attempted before stopping that client; if the cache is busy or
--- cannot be cleared the usable client stays running. When the local client
--- does own the persistent cache it must be stopped to release the lock, and
--- is restored if clearing then fails.
--- @param cfg table
--- @param target string
--- @param selected table[]
--- @return boolean
local function reload_target(cfg, target, selected)
  local roots, buffers = collect_restart_targets(selected)
  local holds_persistent = false
  for _, client in ipairs(selected) do
    if client_owns_persistent_cache(client) then
      holds_persistent = true
      break
    end
  end
  if not holds_persistent then
    local ok, err = index.clear(target, { wait_timeout = 1500 })
    if not ok then
      notify(('could not clear persistent index cache for %s: %s'):format(target, tostring(err)), vim.log.levels.ERROR)
      return false
    end
    if #selected > 0 then
      if not stop_clients(selected) then
        notify('could not stop active NetBeans LSP server before reload', vim.log.levels.WARN)
        return false
      end
      notify('reloading NetBeans LSP project ' .. target .. ' with a fresh index cache...', vim.log.levels.INFO)
      restore_after_restart(cfg, roots, buffers)
    else
      notify('cleared persistent NetBeans index cache for ' .. target .. '; next start will rebuild', vim.log.levels.INFO)
    end
    return true
  end
  if #selected > 0 and not stop_clients(selected) then
    notify('could not stop active NetBeans LSP server before reload', vim.log.levels.WARN)
    return false
  end
  local ok, err = index.clear(target, { wait_timeout = 1500 })
  if not ok then
    notify(('could not clear persistent index cache for %s: %s'):format(target, tostring(err)), vim.log.levels.ERROR)
    if #selected > 0 then
      notify('restoring NetBeans LSP project ' .. target .. ' after failed reload', vim.log.levels.WARN)
      restore_after_restart(cfg, roots, buffers)
    end
    return false
  end
  notify('reloading NetBeans LSP project ' .. target .. ' with a fresh index cache...', vim.log.levels.INFO)
  restore_after_restart(cfg, roots, buffers)
  return true
end

--- Restart all active NetBeans clients, preserving their project/client state.
--- @return boolean
function M.restart()
  local clients = running_clients()
  if #clients == 0 then
    notify('no running NetBeans LSP server to restart', vim.log.levels.INFO)
    return false
  end
  local cfg = current_config()
  local roots, buffers = collect_restart_targets(clients)
  if not stop_clients(clients) then
    notify('could not stop the active NetBeans LSP server in time', vim.log.levels.WARN)
    return false
  end
  notify('restarting NetBeans LSP...', vim.log.levels.INFO)
  restore_after_restart(cfg, roots, buffers)
  return true
end

--- Reload active project(s): clear their persistent index cache and restart
--- them so NetBeans reimports project/dependency data from scratch.
--- `opts.root` targets one exact canonical root without rediscovering a
--- different build root (used by the status panel); CLI `:NbReload` semantics
--- without `opts` are unchanged.
--- @param args table|nil
--- @param opts table|nil { root = string }
--- @return boolean
function M.reload(args, opts)
  opts = opts or {}
  local cfg = current_config()
  local clients = running_clients()
  if opts.root ~= nil then
    local target = canonical_path(opts.root)
    local selected = {}
    for _, client in ipairs(clients) do
      if client_root(client) == target then
        selected[#selected + 1] = client
      end
    end
    return reload_target(cfg, target, selected)
  end
  local raw = trim_arg(args)
  if raw == 'all' then
    local roots, buffers = collect_restart_targets(clients)
    if #clients > 0 and not stop_clients(clients) then
      notify('could not stop active NetBeans LSP server before reload', vim.log.levels.WARN)
      return false
    end
    local result = index.clear_all()
    if #result.skipped > 0 then
      notify(
        ('skipped %d persistent index cache%s in use by another active session'):format(
          #result.skipped,
          #result.skipped == 1 and '' or 's'
        ),
        vim.log.levels.WARN
      )
    end
    if #result.errors > 0 then
      notify('some persistent index caches could not be cleared: ' .. table.concat(result.errors, '; '), vim.log.levels.WARN)
    end
    if #clients > 0 then
      notify('reloading NetBeans LSP projects with fresh index caches...', vim.log.levels.INFO)
      restore_after_restart(cfg, roots, buffers)
    else
      notify(
        ('cleared %d persistent NetBeans index cache%s; next start will rebuild'):format(
          result.cleared,
          result.cleared == 1 and '' or 's'
        ),
        vim.log.levels.INFO
      )
    end
    return #result.errors == 0
  end
  if raw ~= nil then
    local target = resolve_arg_root(raw, clients)
    local selected = {}
    for _, client in ipairs(clients) do
      if client_root(client) == target then
        selected[#selected + 1] = client
      end
    end
    return reload_target(cfg, target, selected)
  end
  if #clients == 0 then
    local target = current_target_root()
    local ok, err = index.clear(target, { wait_timeout = 1500 })
    if not ok then
      notify(('could not clear persistent index cache for %s: %s'):format(target, tostring(err)), vim.log.levels.ERROR)
      return false
    end
    notify('cleared persistent NetBeans index cache for ' .. target .. '; next start will rebuild', vim.log.levels.INFO)
    return true
  end
  local groups = {}
  local order = {}
  for _, client in ipairs(clients) do
    local root = client_root(client)
    local key = root or ''
    if not groups[key] then
      groups[key] = { root = root, clients = {} }
      order[#order + 1] = key
    end
    groups[key].clients[#groups[key].clients + 1] = client
  end
  local ok_all = true
  for _, key in ipairs(order) do
    local group = groups[key]
    if group.root then
      if not reload_target(cfg, group.root, group.clients) then
        ok_all = false
      end
    else
      local roots, buffers = collect_restart_targets(group.clients)
      if not stop_clients(group.clients) then
        notify('could not stop active NetBeans LSP server before reload', vim.log.levels.WARN)
        ok_all = false
      else
        notify('reloading NetBeans LSP buffers...', vim.log.levels.INFO)
        restore_after_restart(cfg, roots, buffers)
      end
    end
  end
  return ok_all
end

--- Clear persistent index cache for current project, a path, or all projects.
--- Active clients using a cleared cache are stopped first; reopen a Java file
--- or use :NbReload to rebuild.
--- @param args table|nil
--- @return boolean
function M.clear_cache(args)
  local raw = trim_arg(args)
  local clients = running_clients()
  if raw == 'all' then
    if #clients > 0 and not stop_clients(clients) then
      notify('could not stop active NetBeans LSP server before clearing caches', vim.log.levels.WARN)
      return false
    end
    local result = index.clear_all()
    local msg = ('cleared %d persistent NetBeans index cache%s'):format(
      result.cleared,
      result.cleared == 1 and '' or 's'
    )
    if #result.skipped > 0 then
      msg = msg .. ('; skipped %d in use by another active session'):format(#result.skipped)
    end
    if #clients > 0 then
      msg = msg .. '; active server stopped, reopen a Java file to rebuild'
    end
    notify(msg, (#result.errors > 0 or #result.skipped > 0) and vim.log.levels.WARN or vim.log.levels.INFO)
    if #result.errors > 0 then
      notify('some persistent index caches could not be cleared: ' .. table.concat(result.errors, '; '), vim.log.levels.WARN)
    end
    return #result.errors == 0
  end
  local target = raw ~= nil and resolve_arg_root(raw, clients) or current_target_root()
  local selected = {}
  for _, client in ipairs(clients) do
    if client_root(client) == target then
      selected[#selected + 1] = client
    end
  end
  local holds_persistent = false
  for _, client in ipairs(selected) do
    if client_owns_persistent_cache(client) then
      holds_persistent = true
      break
    end
  end
  if not holds_persistent then
    local ok, result = index.clear(target, { wait_timeout = 1500 })
    if not ok then
      notify(('could not clear persistent index cache for %s: %s'):format(target, tostring(result)), vim.log.levels.ERROR)
      return false
    end
    if #selected > 0 and not stop_clients(selected) then
      notify('could not stop active NetBeans LSP server after clearing cache', vim.log.levels.WARN)
      return false
    end
    local msg = 'cleared persistent NetBeans index cache for ' .. target
    if #selected > 0 then
      msg = msg .. '; active server stopped, reopen a Java file to rebuild'
    end
    notify(msg, vim.log.levels.INFO)
    return true
  end
  local cfg = current_config()
  local roots, buffers = collect_restart_targets(selected)
  if not stop_clients(selected) then
    notify('could not stop active NetBeans LSP server before clearing cache', vim.log.levels.WARN)
    return false
  end
  local ok, result = index.clear(target, { wait_timeout = 1500 })
  if not ok then
    notify(('could not clear persistent index cache for %s: %s'):format(target, tostring(result)), vim.log.levels.ERROR)
    if #selected > 0 then
      notify('restoring NetBeans LSP project ' .. target .. ' after failed cache clear', vim.log.levels.WARN)
      restore_after_restart(cfg, roots, buffers)
    end
    return false
  end
  local msg = 'cleared persistent NetBeans index cache for ' .. target
    .. '; active server stopped, reopen a Java file to rebuild'
  notify(msg, vim.log.levels.INFO)
  return true
end

function M.update(args)
  local cfg = current_config()
  local arg = trim_arg(args)
  if arg == 'rollback' then
    local result, err = installer.rollback(cfg, {})
    report_result(result, err)
    return
  end
  local result, err = installer.update(cfg, { version = arg, force = args.bang })
  report_result(result, err)
end

function M.rollback()
  local cfg = current_config()
  local result, err = installer.rollback(cfg, {})
  report_result(result, err)
end

function M.repair(args)
  local cfg = current_config()
  local result, err = installer.repair(cfg, { force = args.bang })
  report_result(result, err)
end

--- Show project, server, build-tool, plugin, indexing, and diagnostic status.
--- Opens an interactive status window when a UI is available; otherwise
--- notifies the rendered status text.
--- @param opts table|nil
--- @return table info
--- @return string text
function M.status(opts)
  local info, text = status.show(opts)
  return info, text
end

--- Open a NetBeans session log ("messages", "output", or "stderr").
--- @param args table|string|nil command args or log kind
--- @param opts table|nil
--- @return boolean opened
--- @return string|nil path
function M.logs(args, opts)
  local raw
  if type(args) == 'string' then
    raw = vim.trim(args)
  elseif type(args) == 'table' then
    raw = trim_arg(args)
  end
  if raw == '' then
    raw = nil
  end
  return status.open_logs(raw, opts)
end

local function dap_target_args(args)
  local fargs = args and args.fargs or {}
  local target, rest = nil, {}
  for i, value in ipairs(fargs) do
    if i == 1 and value:match('^[%w.$#]+$') ~= nil and (value:find('.', 1, true) ~= nil or value:sub(1, 1):match('%u') ~= nil) then
      target = value
    else
      rest[#rest + 1] = value
    end
  end
  local joined = table.concat(rest, ' ')
  return target, (joined ~= '' and joined or nil)
end

local function run_dap(args, test, debug)
  local ok, dap_integration = pcall(require, 'netbeans_lsp.integrations.dap')
  if not ok then
    notify('dap integration unavailable', vim.log.levels.ERROR)
    return false
  end
  local target, program_args = dap_target_args(args)
  local opts = { test = test, debug = debug, args = program_args }
  if test then
    if target ~= nil then
      local class_name, method = target:match('^(.+)#([%w_$]+)$')
      opts.test_class = class_name or target
      opts.test_method = method
    end
  else
    opts.main_class = target
  end
  return dap_integration.run(opts)
end

--- Run a Java main class through nvim-dap (NetBeans "java+" adapter).
--- @param args table|nil
--- @return boolean
function M.run_main(args)
  return run_dap(args, false, false)
end

--- Debug a Java main class through nvim-dap.
--- @param args table|nil
--- @return boolean
function M.debug_main(args)
  return run_dap(args, false, true)
end

--- Run one JUnit test class/method through nvim-dap.
--- @param args table|nil
--- @return boolean
function M.run_test(args)
  return run_dap(args, true, false)
end

--- Debug one JUnit test class/method through nvim-dap (attach flow).
--- @param args table|nil
--- @return boolean
function M.debug_test(args)
  return run_dap(args, true, true)
end

--- Reopen (or restore from minimized) the run output panel.
--- @return boolean opened
function M.run_log()
  local ok, panel = pcall(require, 'netbeans_lsp.run_panel')
  if not ok or type(panel.open) ~= 'function' then
    notify('run panel unavailable', vim.log.levels.ERROR)
    return false
  end
  local win = panel.open()
  if not win then
    notify('could not open run panel', vim.log.levels.WARN)
    return false
  end
  return true
end

--- Stop the selected netbeans-lsp.nvim main launch (direct Java or ordinary java+ DAP),
--- optionally by run id. Routes commands through the shared scoped stop action.
--- @param args table|string|integer|nil
--- @return integer stopped
function M.run_stop(args)
  local ok, dap_integration = pcall(require, 'netbeans_lsp.integrations.dap')
  if not ok or type(dap_integration.stop) ~= 'function' then
    notify('dap integration unavailable', vim.log.levels.ERROR)
    return 0
  end
  local raw
  if type(args) == 'string' or type(args) == 'number' then
    raw = tostring(args)
  elseif type(args) == 'table' then
    raw = trim_arg(args)
  end
  raw = raw and vim.trim(raw) or ''
  local stopped, direct_stopped
  if raw ~= '' then
    local run_id = tonumber(raw)
    if not run_id then
      notify('NbRunStop expects a numeric run id', vim.log.levels.ERROR)
      return 0
    end
    stopped, direct_stopped = dap_integration.stop({ run_id = run_id })
  else
    local panel = require('netbeans_lsp.run_panel')
    local run = panel.current_run()
    if not run then
      notify('no active run to stop', vim.log.levels.WARN)
      return 0
    end
    if type(dap_integration.stop_selected) == 'function' then
      stopped, direct_stopped = dap_integration.stop_selected()
    else
      stopped, direct_stopped = dap_integration.stop({ run_id = run.id })
    end
  end
  if stopped > 0 then
    if direct_stopped == stopped then
      notify(('Stopped %d direct application launch%s.'):format(stopped, stopped == 1 and '' or 's'))
    elseif direct_stopped == 0 then
      notify(('Stop requested for %d application launch%s; awaiting confirmation.'):format(
        stopped,
        stopped == 1 and '' or 's'
      ))
    else
      local pending = stopped - direct_stopped
      notify((
        'Stopped %d direct application launch%s; stop requested for %d application launch%s awaiting confirmation.'
      ):format(
        direct_stopped,
        direct_stopped == 1 and '' or 's',
        pending,
        pending == 1 and '' or 's'
      ))
    end
  else
    notify('no active application launch for this run', vim.log.levels.WARN)
  end
  return stopped
end

--- Extract a superclass from the class at the cursor (interactive prompts).
--- @return boolean
function M.extract_superclass()
  local ok, refactoring = pcall(require, 'netbeans_lsp.refactoring')
  if not ok then
    notify('refactoring unavailable', vim.log.levels.ERROR)
    return false
  end
  return refactoring.extract_superclass()
end

--- Extract an interface from the class at the cursor (interactive prompts).
--- @return boolean
function M.extract_interface()
  local ok, refactoring = pcall(require, 'netbeans_lsp.refactoring')
  if not ok then
    notify('refactoring unavailable', vim.log.levels.ERROR)
    return false
  end
  return refactoring.extract_interface()
end

--- Register all user commands. Safe to call repeatedly.
--- @param cfg table|nil
function M.setup(cfg)
  local _ = cfg
  vim.api.nvim_create_user_command('NbInstall', function(args)
    M.install(args)
  end, { desc = 'Install missing netbeans-lsp.nvim runtime components' })
  vim.api.nvim_create_user_command('NbUpdate', function(args)
    M.update(args)
  end, {
    desc = 'Update managed netbeans-lsp.nvim components (or pass "rollback")',
    nargs = '?',
    complete = function()
      return { 'rollback' }
    end,
  })
  vim.api.nvim_create_user_command('NbRollback', function()
    M.rollback()
  end, { desc = 'Roll back to the previous managed NetBeans version' })
  vim.api.nvim_create_user_command('NbRepair', function(args)
    M.repair(args)
  end, { desc = 'Repair a broken managed installation', bang = true })
  vim.api.nvim_create_user_command('NbStatus', function()
    M.status()
  end, { desc = 'Show NetBeans LSP server, project, build, and diagnostic status' })
  vim.api.nvim_create_user_command('NbLogs', function(args)
    M.logs(args)
  end, {
    desc = 'Open a NetBeans LSP session log',
    nargs = '?',
    complete = function(arglead)
      local out = {}
      for _, kind in ipairs({ 'messages', 'output', 'stderr' }) do
        if vim.startswith(kind, arglead) then
          out[#out + 1] = kind
        end
      end
      return out
    end,
  })
  vim.api.nvim_create_user_command('NbCancel', function()
    M.cancel()
  end, { desc = 'Cancel a background netbeans-lsp.nvim installation' })
  vim.api.nvim_create_user_command('NbTrust', function(args)
    M.trust(args)
  end, {
    desc = 'Trust a Java project for automatic import and build execution',
    nargs = '?',
    complete = 'dir',
  })
  vim.api.nvim_create_user_command('NbUntrust', function(args)
    M.untrust(args)
  end, {
    desc = 'Mark a Java project as not trusted',
    nargs = '?',
    complete = 'dir',
  })
  vim.api.nvim_create_user_command('NbRestart', function()
    M.restart()
  end, {
    desc = 'Restart active NetBeans LSP client(s) using the current configuration',
  })
  vim.api.nvim_create_user_command('NbReload', function(args)
    M.reload(args)
  end, {
    desc = 'Reload NetBeans project(s) with fresh persistent index caches',
    nargs = '?',
    complete = function(arglead)
      if vim.startswith('all', arglead) then
        return { 'all' }
      end
      return {}
    end,
  })
  vim.api.nvim_create_user_command('NbClearCache', function(args)
    M.clear_cache(args)
  end, {
    desc = 'Clear persistent NetBeans project index cache',
    nargs = '?',
    complete = function(arglead)
      if vim.startswith('all', arglead) then
        return { 'all' }
      end
      return {}
    end,
  })
  vim.api.nvim_create_user_command('NbRun', function(args)
    M.run_main(args)
  end, {
    desc = 'Run a Java main class via nvim-dap (optional main class and program args)',
    nargs = '*',
  })
  vim.api.nvim_create_user_command('NbDebug', function(args)
    M.debug_main(args)
  end, {
    desc = 'Debug a Java main class via nvim-dap (optional main class and program args)',
    nargs = '*',
  })
  vim.api.nvim_create_user_command('NbRunLog', function()
    M.run_log()
  end, { desc = 'Reopen or restore the run output panel' })
  vim.api.nvim_create_user_command('NbRunStop', function(args)
    M.run_stop(args)
  end, {
    desc = 'Stop the selected netbeans-lsp.nvim main launch: direct Java or java+ DAP (optional run id)',
    nargs = '?',
  })
  vim.api.nvim_create_user_command('NbStop', function(args)
    M.run_stop(args)
  end, {
    desc = 'Stop the selected netbeans-lsp.nvim main launch: direct Java or java+ DAP (optional run id)',
    nargs = '?',
  })
  vim.api.nvim_create_user_command('NbTest', function(args)
    M.run_test(args)
  end, {
    desc = 'Run a JUnit test class or method (Class[#method]) via the build tool test runner',
    nargs = '?',
  })
  vim.api.nvim_create_user_command('NbDebugTest', function(args)
    M.debug_test(args)
  end, {
    desc = 'Debug a JUnit test class or method (Class[#method]) via nvim-dap attach',
    nargs = '?',
  })
  vim.api.nvim_create_user_command('NbExtractSuperclass', function()
    M.extract_superclass()
  end, { desc = 'Extract a superclass from the class at the cursor (interactive)' })
  vim.api.nvim_create_user_command('NbExtractInterface', function()
    M.extract_interface()
  end, { desc = 'Extract an interface from the class at the cursor (interactive)' })
end

return M
