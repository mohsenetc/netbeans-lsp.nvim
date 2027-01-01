--- Project and installation status for `:NbStatus`, plus log viewing helpers
--- used by its interactive actions.

local M = {}

local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local gradle_core = require('netbeans_lsp.gradle')
local installer = require('netbeans_lsp.installer')
local jdk = require('netbeans_lsp.jdk')
local progress = require('netbeans_lsp.progress')
local root_mod = require('netbeans_lsp.root')
local state = require('netbeans_lsp.state')

local log_seq = 0
local panel_bufnr ---@type integer|nil
local panel_subject ---@type table|nil

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
end

local function canonical(path)
  if type(path) ~= 'string' or path == '' then
    return path
  end
  return activation.canonical(path)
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

local function plugin_state()
  local ok, plugin = pcall(require, 'netbeans_lsp')
  if ok and type(plugin) == 'table' and type(plugin.config) == 'table' then
    return plugin.config, type(plugin.config.options) == 'table' and plugin.config.options or {}
  end
  return {}, config.resolve({}) or {}
end

local function module_available(module_name, command)
  if package.loaded[module_name] then
    return true
  end
  local module_path = module_name:gsub('%.', '/')
  local found = vim.api.nvim_get_runtime_file('lua/' .. module_path .. '/init.lua', false)
  if type(found) == 'table' and #found > 0 then
    return true
  end
  found = vim.api.nvim_get_runtime_file('lua/' .. module_path .. '.lua', false)
  if type(found) == 'table' and #found > 0 then
    return true
  end
  if type(command) == 'string' and command ~= '' and vim.fn.exists(command) == 2 then
    return true
  end
  return false
end

local function plugin_availability(enabled, module_name, command)
  if not enabled then
    return { state = 'disabled', label = 'Disabled' }
  end
  if module_available(module_name, command) then
    return { state = 'available', label = 'Available' }
  end
  return { state = 'missing', label = 'Missing' }
end

local function jdk_summary(info, home)
  local vendor = type(info) == 'table' and info.vendor or nil
  local major = type(info) == 'table' and info.major or nil
  if not major and type(info) == 'table' then
    major = jdk.major_version(info)
  end
  local version = type(info) == 'table' and info.version or nil
  if vendor and major then
    return ('%s %s'):format(vendor, tostring(major))
  elseif major then
    return 'Java ' .. tostring(major)
  elseif vendor and version then
    return ('%s %s'):format(vendor, tostring(version))
  elseif version then
    return tostring(version)
  elseif type(home) == 'string' and home ~= '' then
    return home
  end
  return 'unknown'
end

local function current_buffer()
  local bufnr = vim.api.nvim_get_current_buf()
  if vim.api.nvim_buf_is_valid(bufnr) then
    return bufnr
  end
  return nil
end

local function is_stopped(client)
  if type(client) ~= 'table' then
    return true
  end
  if type(client.is_stopped) == 'function' then
    local ok, stopped = pcall(client.is_stopped, client)
    if ok and stopped then
      return true
    end
  elseif client.is_stopped == true then
    return true
  end
  return false
end

local function client_root(client)
  local cfg = type(client) == 'table' and client.config or nil
  if type(cfg) == 'table' and type(cfg.root_dir) == 'string' and cfg.root_dir ~= '' then
    return canonical(cfg.root_dir)
  end
  if type(client) == 'table' and type(client.root_dir) == 'string' then
    return canonical(client.root_dir)
  end
  return nil
end

local function filter_live(list)
  local out = {}
  for _, client in ipairs(list or {}) do
    if type(client) == 'table' and not is_stopped(client) then
      out[#out + 1] = client
    end
  end
  return out
end

local function partition_clients(all_clients, initialized_clients)
  local initialized = filter_live(initialized_clients)
  local initialized_ids = {}
  for _, client in ipairs(initialized) do
    if client.id ~= nil then
      initialized_ids[client.id] = true
    end
  end
  local pending = {}
  for _, client in ipairs(filter_live(all_clients)) do
    if client.id == nil or not initialized_ids[client.id] then
      pending[#pending + 1] = client
    end
  end
  return initialized, pending
end

local function discover_project(bufnr)
  if type(bufnr) == 'number' and vim.api.nvim_buf_is_valid(bufnr) then
    local info = root_mod.resolve(bufnr)
    if info and type(info.root) == 'string' and info.root ~= '' then
      return canonical(info.root), info
    end
  end
  local cwd_info = root_mod.resolve(vim.uv.cwd())
  if cwd_info and type(cwd_info.root) == 'string' and cwd_info.root ~= '' then
    return canonical(cwd_info.root), cwd_info
  end
  return nil, nil
end

--- Select clients for the requested buffer: actual attached clients always
--- win over project-root matches so explicit native roots are honored, and
--- initializing clients are kept separate from initialized ones.
local function select_clients(bufnr, discovered_root)
  if type(bufnr) == 'number' and vim.api.nvim_buf_is_valid(bufnr) then
    local attached_initialized = vim.lsp.get_clients({ name = 'netbeans', bufnr = bufnr }) or {}
    local attached_all = vim.lsp.get_clients({
      name = 'netbeans',
      bufnr = bufnr,
      _uninitialized = true,
    }) or {}
    local initialized, pending = partition_clients(attached_all, attached_initialized)
    if #initialized > 0 or #pending > 0 then
      return { initialized = initialized, pending = pending, attached = true }
    end
  end
  local all = vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }) or {}
  local initialized_clients = vim.lsp.get_clients({ name = 'netbeans' }) or {}
  local initialized, pending = partition_clients(all, initialized_clients)
  local function matches(client)
    local cr = client_root(client)
    if discovered_root then
      return cr == discovered_root
    end
    return cr == nil
  end
  local function filter(list)
    local out = {}
    for _, client in ipairs(list) do
      if matches(client) then
        out[#out + 1] = client
      end
    end
    return out
  end
  return { initialized = filter(initialized), pending = filter(pending), attached = false }
end

local function session_for_client(client)
  if type(client) ~= 'table' then
    return nil
  end
  if type(client.id) == 'number' then
    local session = state.for_client(client.id)
    if session then
      return session
    end
  end
  local cfg = client.config
  if type(cfg) == 'table' and type(cfg._netbeans_lsp_session) == 'table' then
    return cfg._netbeans_lsp_session
  end
  if type(client.id) == 'number' then
    return state.pending_session(client.id)
  end
  return nil
end

local function session_launcher_version(session)
  if type(session) ~= 'table' then
    return nil
  end
  if type(session.launcher_version) == 'string' and session.launcher_version ~= '' then
    return session.launcher_version
  end
  if type(session.launcher_bundle) == 'string' and session.launcher_bundle ~= '' then
    local version = installer.detect_version(session.launcher_bundle)
    if version then
      return version
    end
  end
  if type(session.launcher) == 'string' and session.launcher ~= '' then
    local bundle = installer.validate_bundle(session.launcher)
    if bundle then
      local version = installer.detect_version(bundle.root)
      if version then
        return version
      end
    end
  end
  return nil
end

local function log_paths_for_session(session, root, source)
  if type(session) ~= 'table' then
    return nil
  end
  local dir = session.logs_dir
  if not dir and type(session.stderr_log) == 'string' then
    dir = vim.fs.dirname(session.stderr_log)
  end
  return {
    session = session,
    root = root or session.root,
    source = source,
    dir = dir,
    messages = session.messages_log,
    output = session.output_log,
    stderr = session.stderr_log,
  }
end

local function recent_session_for_root(root)
  if type(root) ~= 'string' or root == '' then
    return nil
  end
  local recent = state.recent_sessions(1, root)
  if type(recent) == 'table' and recent[1] then
    return state.paths_from_dir(recent[1])
  end
  return nil
end

local function resolve_context(bufnr)
  local discovered_root, discovered_info = discover_project(bufnr)
  local clients = select_clients(bufnr, discovered_root)
  local initialized_client = clients.initialized[1]
  local pending_client = clients.pending[1]
  local client = initialized_client or pending_client
  local client_claimed_root = client and client_root(client) or nil
  local project_root = client_claimed_root or discovered_root
  local project_info = project_root and root_mod.resolve(project_root) or nil
  local build_root = project_root
  local build_info = project_info
  if
    project_root
    and discovered_root
    and discovered_root ~= project_root
    and discovered_info
    and discovered_info.kind
    and discovered_info.kind ~= 'git'
    and root_mod.is_ancestor(project_root, discovered_root)
  then
    build_root = discovered_root
    build_info = discovered_info
  end
  local session = session_for_client(client)
  local logs = log_paths_for_session(session, project_root, 'client')
  if not logs then
    local fallback = recent_session_for_root(project_root)
    if fallback then
      logs = log_paths_for_session(fallback, project_root, 'project_history')
    end
  end
  return {
    bufnr = bufnr,
    discovered_root = discovered_root,
    discovered_info = discovered_info,
    initialized = clients.initialized,
    pending = clients.pending,
    attached = clients.attached,
    initialized_client = initialized_client,
    pending_client = pending_client,
    client = client,
    project_root = project_root,
    project_info = project_info,
    build_root = build_root,
    build_info = build_info,
    session = session,
    logs = logs,
  }
end

local function maven_wrapper_version(root)
  local path = vim.fs.joinpath(root, '.mvn', 'wrapper', 'maven-wrapper.properties')
  local text = read_text(path)
  if not text then
    return nil
  end
  local url = text:match('distributionUrl%s*=%s*([^\r\n]+)')
  if not url then
    return nil
  end
  local normalized = url:gsub('\\:', ':'):gsub('\\=', '=')
  local version = normalized:match('apache%-maven%-([%d][%d%.]*)%-')
    or normalized:match('apache%-maven%-([%d][%d%.]*)%.zip')
    or normalized:match('maven%-([%d][%d%.]*)%-')
    or normalized:match('maven%-([%d][%d%.]*)%.zip')
  return version
end

local function collect_build_system(root, root_info)
  local build = {
    kind = 'unknown',
    name = 'unknown',
    version = nil,
    label = 'unknown',
  }
  if not root then
    return build
  end
  local kind = root_info and root_info.kind or nil
  if kind == nil then
    local info = root_mod.resolve(root)
    kind = info and info.kind or nil
  end
  if kind == 'gradle' then
    local version
    local dsl
    local ok, integration = pcall(require, 'netbeans_lsp.integrations.gradle')
    if ok and type(integration) == 'table' and type(integration.resolve_project) == 'function' then
      local project = integration.resolve_project(root)
      if project then
        version = project.wrapper_version
        dsl = project.dsl
      end
    end
    if not version then
      local req = jdk.project_requirements(root)
      version = req.gradle_version
    end
    build = {
      kind = 'gradle',
      name = 'Gradle',
      version = version,
      dsl = dsl,
      label = version and ('Gradle ' .. tostring(version)) or 'Gradle',
    }
  elseif kind == 'maven' then
    local version = maven_wrapper_version(root)
    build = {
      kind = 'maven',
      name = 'Maven',
      version = version,
      label = version and ('Maven ' .. tostring(version)) or 'Maven',
    }
  elseif kind == 'ant' then
    build = { kind = 'ant', name = 'Ant', label = 'Ant' }
  end
  return build
end

local function project_trusted_for_status(root, cfg)
  if not root then
    return false
  end
  if type(cfg.activation) == 'table' and cfg.activation.trust == false then
    return true
  end
  return activation.get_decision(root, cfg) == true
end

--- Build a read-only info table from captured resolution fields. Never probes
--- the JDK launcher, so rendering a live snapshot cannot execute project code.
local function resolution_info_snapshot(resolution)
  local source = type(resolution.info) == 'table' and resolution.info or nil
  local vendor = (source and source.vendor) or resolution.vendor
  local version = (source and source.version) or resolution.version
  local spec = (source and source.spec_version) or resolution.spec_version
  local major = (source and source.major) or resolution.major
  if not source and not vendor and not version and not spec and not major then
    return nil
  end
  return {
    home = (source and source.home) or resolution.home or resolution.jdk_home,
    vendor = vendor,
    major = major,
    version = version or spec,
    spec_version = spec,
    runtime_version = source and source.runtime_version or nil,
  }
end

local function captured_gradle_label(resolution, info, home)
  if type(resolution.info) == 'table' then
    return jdk_summary(info, home)
  end
  local vendor = (type(info) == 'table' and info.vendor) or resolution.vendor
  local major = (type(info) == 'table' and info.major) or resolution.major
  local version = (type(info) == 'table' and info.version)
    or resolution.version
    or resolution.spec_version
  if vendor and major then
    return ('%s %s'):format(tostring(vendor), tostring(major))
  elseif major then
    return 'Java ' .. tostring(major)
  elseif vendor and version then
    return ('%s %s'):format(tostring(vendor), tostring(version))
  elseif version then
    return tostring(version)
  elseif type(home) == 'string' and home ~= '' then
    return home
  end
  return 'unknown'
end

local function gradle_resolution_status(resolution, plugin_cfg, active_server_jdk, active)
  if type(resolution) ~= 'table' then
    return { state = 'unknown', label = 'unknown', active = active }
  end
  if resolution.error then
    return {
      state = 'error',
      label = 'error: ' .. tostring(resolution.error),
      error = tostring(resolution.error),
      requested_major = resolution.requested_major,
      effective = resolution.effective,
      active = active,
    }
  end
  if resolution.effective == 'gradle_jdk' and (resolution.home or resolution.jdk_home) then
    local home = resolution.home or resolution.jdk_home
    local info = resolution_info_snapshot(resolution)
    return {
      state = 'ok',
      label = captured_gradle_label(resolution, info, home),
      home = home,
      info = info,
      source = resolution.source,
      major = resolution.major or (info and info.major),
      effective = 'gradle_jdk',
      active = active,
      note = resolution.note,
      project_default = resolution.project_default,
    }
  end
  if resolution.effective == 'server' then
    local home, info, source
    if active then
      if type(active_server_jdk) ~= 'table' or (not active_server_jdk.home and not active_server_jdk.info) then
        return {
          state = 'unknown',
          label = 'unknown',
          source = resolution.source,
          effective = 'server',
          active = true,
          note = resolution.note,
          project_default = resolution.project_default,
        }
      end
      home = active_server_jdk.home or resolution.home
      info = active_server_jdk.info or resolution.info
      source = active_server_jdk.source or resolution.source
    else
      home = resolution.home or (type(plugin_cfg) == 'table' and plugin_cfg.jdk_home or nil)
      info = (type(plugin_cfg) == 'table' and plugin_cfg.jdk_info or nil) or resolution.info
      source = resolution.source or (type(plugin_cfg) == 'table' and plugin_cfg.jdk_source or nil)
    end
    return {
      state = 'ok',
      label = (info or home) and jdk_summary(info, home) or 'unknown',
      home = home,
      info = info,
      source = source,
      major = (info and info.major) or resolution.major,
      effective = 'server',
      active = active,
      note = resolution.note,
      project_default = resolution.project_default,
    }
  end
  return {
    state = 'unknown',
    label = 'unknown',
    effective = resolution.effective,
    active = active,
    note = resolution.note,
    project_default = resolution.project_default,
  }
end

local function collect_gradle_jdk(cfg, root, build, plugin_cfg, active_server_jdk, active, session)
  if build.kind ~= 'gradle' then
    return {
      state = 'not_applicable',
      label = build.kind == 'maven' and 'not used (Maven)' or 'unknown',
    }
  end
  if not root then
    return { state = 'unknown', label = 'unknown', reason = 'no project root' }
  end
  if not project_trusted_for_status(root, cfg) then
    return {
      state = 'unknown',
      label = 'unknown (project not trusted)',
      reason = 'project not trusted',
    }
  end
  if active then
    local live = type(session) == 'table' and session.gradle or nil
    if type(live) ~= 'table' then
      return {
        state = 'unknown',
        label = 'unknown',
        reason = 'live Gradle runtime metadata unavailable',
        active = true,
      }
    end
    return gradle_resolution_status(live, plugin_cfg, active_server_jdk, true)
  end
  local ok, resolution = pcall(gradle_core.resolve_runtime, cfg, root, { ensure = false })
  if not ok then
    local err = tostring(resolution)
    return { state = 'error', label = 'error: ' .. err, error = err }
  end
  return gradle_resolution_status(resolution, plugin_cfg, active_server_jdk, false)
end

local function project_java_buffers(root)
  local buffers = {}
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
      local name = vim.api.nvim_buf_get_name(bufnr)
      local java = vim.bo[bufnr].filetype == 'java' or (name ~= '' and name:match('%.java$') ~= nil)
      if java then
        if not root or name == '' then
          buffers[#buffers + 1] = bufnr
        else
          local absolute = canonical(name)
          if absolute and root_mod.is_ancestor(root, absolute) then
            buffers[#buffers + 1] = bufnr
          end
        end
      end
    end
  end
  return buffers
end

local function collect_diagnostics(root, bufnr)
  local result = { errors = 0, warnings = 0, infos = 0, hints = 0, buffers = 0 }
  local severity = vim.diagnostic and vim.diagnostic.severity or {}
  local error_sev = severity.ERROR or 1
  local warn_sev = severity.WARN or 2
  local info_sev = severity.INFO or 3
  local hint_sev = severity.HINT or 4
  local buffers = project_java_buffers(root)
  if #buffers == 0 and bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    if vim.bo[bufnr].filetype == 'java' or vim.api.nvim_buf_get_name(bufnr):match('%.java$') then
      buffers = { bufnr }
    end
  end
  result.buffers = #buffers
  if not vim.diagnostic or type(vim.diagnostic.get) ~= 'function' then
    result.label = 'unknown'
    return result
  end
  for _, buffer in ipairs(buffers) do
    local ok, diagnostics = pcall(vim.diagnostic.get, buffer)
    if ok and type(diagnostics) == 'table' then
      for _, diagnostic in ipairs(diagnostics) do
        local sev = diagnostic.severity
        if sev == error_sev then
          result.errors = result.errors + 1
        elseif sev == warn_sev then
          result.warnings = result.warnings + 1
        elseif sev == info_sev then
          result.infos = result.infos + 1
        elseif sev == hint_sev then
          result.hints = result.hints + 1
        end
      end
    end
  end
  local text = ('%d error%s'):format(result.errors, result.errors == 1 and '' or 's')
  if result.warnings > 0 then
    text = text .. (', %d warning%s'):format(result.warnings, result.warnings == 1 and '' or 's')
  end
  result.label = text
  return result
end

local function collect_indexing(client, plugin_cfg, pending)
  if not client then
    local label = (plugin_cfg.setup_pending or installer.is_installing()) and 'unknown (starting)' or 'unknown'
    return { state = 'unknown', label = label }
  end
  if pending then
    return { state = 'unknown', label = 'unknown (starting)' }
  end
  local st = progress.client_state(client.id)
  if not st then
    return { state = 'unknown', label = 'unknown' }
  end
  if type(st.failures) == 'table' and #st.failures > 0 then
    return {
      state = 'failed',
      label = ('Failed (%d failure%s)'):format(#st.failures, #st.failures == 1 and '' or 's'),
      failures = st.failures,
    }
  end
  if st.indexed then
    return { state = 'complete', label = 'Complete', last_status = st.last_status }
  end
  if type(st.phase) == 'table' then
    local detail = st.phase.title or ''
    if type(st.phase.message) == 'string' and st.phase.message ~= '' and st.phase.message ~= detail then
      detail = detail .. ': ' .. st.phase.message
    end
    return {
      state = 'in_progress',
      label = detail ~= '' and ('In progress: ' .. detail) or 'In progress',
      phase = st.phase,
    }
  end
  if st.started or (type(st.tokens) == 'table' and next(st.tokens) ~= nil) then
    return { state = 'in_progress', label = 'In progress' }
  end
  return { state = 'unknown', label = 'unknown' }
end

local function collect_conflicts(bufnr)
  if not bufnr then
    return {}
  end
  local ok, conflicts = pcall(require, 'netbeans_lsp.conflicts')
  if ok and type(conflicts) == 'table' and type(conflicts.conflict_names) == 'function' then
    local names = conflicts.conflict_names(bufnr)
    if type(names) == 'table' then
      return names
    end
  end
  return {}
end

local function display_path(path)
  if type(path) ~= 'string' or path == '' then
    return 'unknown'
  end
  local relative = vim.fn.fnamemodify(path, ':.')
  if type(relative) == 'string' and relative ~= '' and relative ~= '.' and not relative:match('^%.%.') then
    return relative
  end
  return path
end

--- Collect structured status information. Never throws on missing optional
--- state; unavailable values are reported as unknown.
--- @param opts table|nil { bufnr = integer, cfg = table }
--- @return table
function M.collect(opts)
  opts = opts or {}
  local plugin_cfg, cfg = plugin_state()
  cfg = opts.cfg or cfg or {}
  local bufnr = opts.bufnr or current_buffer()
  local ctx = resolve_context(bufnr)
  local initialized = ctx.initialized
  local pending = ctx.pending
  local client = ctx.client

  local server_state, server_label
  if plugin_cfg.setup_error then
    server_state, server_label = 'error', 'Error'
  elseif #initialized > 0 then
    server_state, server_label = 'running', 'Running'
  elseif #pending > 0 then
    server_state, server_label = 'starting', 'Starting'
  elseif plugin_cfg.setup_pending or installer.is_installing() then
    server_state, server_label = 'starting', 'Starting'
  elseif not plugin_cfg.launcher then
    server_state, server_label = 'not_configured', 'Not configured'
  else
    server_state, server_label = 'stopped', 'Stopped'
  end

  local st = installer.status(cfg)
  local active = client ~= nil
  local version
  local server_jdk = {
    home = nil,
    info = nil,
    source = nil,
    missing = false,
    active = active,
    next_launch = not active,
  }
  if active then
    local session = ctx.session
    version = session_launcher_version(session) or 'unknown'
    if session then
      server_jdk.home = session.jdk_home
      server_jdk.info = session.jdk_info
      server_jdk.source = session.jdk_source
      server_jdk.missing = session.jdk_missing == true
    end
  else
    version = plugin_cfg.launcher_version
    if not version and st.current then
      version = st.current
    end
    if not version and type(plugin_cfg.launcher) == 'string' and plugin_cfg.launcher ~= '' then
      local bundle = installer.validate_bundle(plugin_cfg.launcher)
      if bundle then
        version = installer.detect_version(bundle.root)
      end
    end
    if not version and st.configured_version then
      version = 'unknown (configured ' .. tostring(st.configured_version) .. ')'
    end
    version = version or 'unknown'
    server_jdk.home = plugin_cfg.jdk_home
    server_jdk.info = plugin_cfg.jdk_info
    server_jdk.source = plugin_cfg.jdk_source
    server_jdk.missing = plugin_cfg.jdk_missing == true
  end
  if server_jdk.home or server_jdk.info then
    server_jdk.label = jdk_summary(server_jdk.info, server_jdk.home)
  elseif server_jdk.missing then
    server_jdk.label = 'missing'
  else
    server_jdk.label = 'unknown'
  end

  local build_system = collect_build_system(ctx.build_root, ctx.build_info)
  local requirements = ctx.build_root and jdk.project_requirements(ctx.build_root) or {}
  local java_target = {
    major = requirements.target_major,
    source = requirements.target_source,
    notes = requirements.notes,
    label = requirements.target_major and tostring(requirements.target_major) or 'unknown',
  }
  local gradle_jdk = collect_gradle_jdk(
    cfg,
    ctx.build_root,
    build_system,
    plugin_cfg,
    server_jdk,
    active,
    ctx.session
  )
  local indexing = collect_indexing(
    client,
    plugin_cfg,
    ctx.initialized_client == nil and ctx.pending_client ~= nil
  )
  local maven_plugin = plugin_availability(
    cfg.features and cfg.features.maven == true,
    'maven',
    ':Maven'
  )
  local gradle_plugin = plugin_availability(
    cfg.features and cfg.features.gradle == true,
    'overseer',
    ':OverseerRun'
  )
  local diagnostics = collect_diagnostics(ctx.build_root, bufnr)
  local conflicts = collect_conflicts(bufnr)
  local mapping = {
    buffer = bufnr,
    server = {
      state = server_state,
      label = server_label,
      clients = #initialized,
      pending = #pending,
      attached = ctx.attached,
    },
    version = version,
    server_jdk = server_jdk,
    project = {
      root = ctx.project_root,
      build_root = ctx.build_root,
      display = display_path(ctx.project_root),
      kind = (ctx.build_info and ctx.build_info.kind)
        or (ctx.project_info and ctx.project_info.kind)
        or nil,
    },
    build_system = build_system,
    gradle_jdk = gradle_jdk,
    java_target = java_target,
    indexing = indexing,
    maven_plugin = maven_plugin,
    gradle_plugin = gradle_plugin,
    diagnostics = diagnostics,
    conflicts = conflicts,
    logs = ctx.logs,
    setup_error = plugin_cfg.setup_error,
    manifest_error = st.manifest_error,
    profile = plugin_cfg.profile or cfg.profile,
  }
  return mapping
end

--- Render collected status as the human-readable `:NbStatus` view.
--- @param info table result of M.collect()
--- @return string
function M.render(info)
  local function row(label, value)
    return ('%-16s%s'):format(label, tostring(value or 'unknown'))
  end
  local lines = {
    'NetBeans Java',
    '─────────────────────────────────────',
    row('Server', info.server.label),
    row('Version', info.version),
    row('Server JDK', info.server_jdk.label),
    row('Project', info.project.display),
    row('Build system', info.build_system.label),
    row('Gradle JDK', info.gradle_jdk.label),
    row('Java target', info.java_target.label),
    row('Indexing', info.indexing.label),
    row('Maven plugin', info.maven_plugin.label),
    row('Gradle plugin', info.gradle_plugin.label),
    row('Diagnostics', info.diagnostics.label),
  }
  if type(info.conflicts) == 'table' and #info.conflicts > 0 then
    lines[#lines + 1] = row('Conflicts', table.concat(info.conflicts, ', ') .. ' attached')
  end
  if type(info.setup_error) == 'string' and info.setup_error ~= '' then
    lines[#lines + 1] = row('Setup error', info.setup_error)
  end
  if type(info.manifest_error) == 'string' and info.manifest_error ~= '' then
    lines[#lines + 1] = row('Manifest error', info.manifest_error)
  end
  lines[#lines + 1] = '─────────────────────────────────────'
  lines[#lines + 1] = ''
  lines[#lines + 1] = '[r] Restart    [l] Logs    [i] Reimport'
  return table.concat(lines, '\n')
end

local function close_window(winid)
  if type(winid) == 'number' and vim.api.nvim_win_is_valid(winid) then
    pcall(vim.api.nvim_win_close, winid, true)
  end
end

local function status_buffer()
  local existing = vim.fn.bufnr('netbeans-lsp.nvim://status')
  if existing > 0 and vim.api.nvim_buf_is_valid(existing) then
    return existing
  end
  local bufnr = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, bufnr, 'netbeans-lsp.nvim://status')
  vim.bo[bufnr].bufhidden = 'wipe'
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].buftype = 'nofile'
  return bufnr
end

local function set_status_lines(bufnr, text)
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text, '\n', { plain = true }))
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].modified = false
end

local function bind_status_actions(bufnr, winid, target)
  target = target or {}
  local function action(fn)
    return function()
      close_window(winid)
      local ok, err = pcall(fn)
      if not ok then
        notify('status action failed: ' .. tostring(err), vim.log.levels.ERROR)
      end
    end
  end
  vim.keymap.set('n', 'q', function()
    close_window(winid)
  end, { buffer = bufnr, nowait = true, silent = true, desc = 'Close NetBeans LSP status' })
  vim.keymap.set('n', '<Esc>', function()
    close_window(winid)
  end, { buffer = bufnr, nowait = true, silent = true, desc = 'Close NetBeans LSP status' })
  vim.keymap.set('n', 'r', action(function()
    require('netbeans_lsp.commands').restart()
  end), { buffer = bufnr, nowait = true, silent = true, desc = 'Restart NetBeans LSP' })
  vim.keymap.set('n', 'l', action(function()
    require('netbeans_lsp.commands').logs(nil, {
      bufnr = target.bufnr,
      logs = target.logs,
    })
  end), { buffer = bufnr, nowait = true, silent = true, desc = 'Open NetBeans LSP logs' })
  vim.keymap.set('n', 'i', action(function()
    if type(target.project_root) ~= 'string' or target.project_root == '' then
      notify('no project root to reimport', vim.log.levels.WARN)
      return
    end
    require('netbeans_lsp.commands').reload(nil, { root = target.project_root })
  end), { buffer = bufnr, nowait = true, silent = true, desc = 'Reimport NetBeans project' })
end

local function open_status_window(text, target)
  local bufnr = status_buffer()
  set_status_lines(bufnr, text)
  vim.bo[bufnr].filetype = 'netbeans-lsp.nvim-status'
  local existing_win = vim.fn.win_findbuf(bufnr)[1]
  if existing_win and vim.api.nvim_win_is_valid(existing_win) then
    pcall(vim.api.nvim_set_current_win, existing_win)
    bind_status_actions(bufnr, existing_win, target)
    return bufnr, existing_win
  end
  local width = 40
  for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
    width = math.max(width, vim.fn.strdisplaywidth(line) + 2)
  end
  width = math.min(width, math.max(20, vim.o.columns - 4))
  local lines = vim.api.nvim_buf_line_count(bufnr)
  local height = math.min(lines, math.max(1, vim.o.lines - 4))
  local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))
  local ok, winid = pcall(vim.api.nvim_open_win, bufnr, true, {
    relative = 'editor',
    width = width,
    height = height,
    row = row,
    col = col,
    style = 'minimal',
    border = 'rounded',
  })
  if not ok or not winid then
    return bufnr, nil
  end
  vim.wo[winid].wrap = false
  vim.wo[winid].cursorline = true
  vim.wo[winid].number = false
  vim.wo[winid].relativenumber = false
  vim.wo[winid].signcolumn = 'no'
  bind_status_actions(bufnr, winid, target)
  return bufnr, winid
end

--- Show `:NbStatus`. Opens an interactive scratch window when a UI is
--- available; otherwise (or with `opts.ui == false`) notifies the rendered
--- status text.
--- @param opts table|nil { bufnr = integer, cfg = table, ui = boolean, notify = boolean }
--- @return table info
--- @return string text
--- @return integer|nil bufnr
--- @return integer|nil winid
function M.show(opts)
  opts = opts or {}
  local current = current_buffer()
  local from_panel = panel_bufnr ~= nil
    and vim.api.nvim_buf_is_valid(panel_bufnr)
    and current == panel_bufnr
  local collect_opts = opts
  if
    opts.bufnr == nil
    and from_panel
    and panel_subject
    and type(panel_subject.bufnr) == 'number'
    and vim.api.nvim_buf_is_valid(panel_subject.bufnr)
  then
    collect_opts = vim.tbl_extend('force', opts, { bufnr = panel_subject.bufnr })
  end
  local info = M.collect(collect_opts)
  local text = M.render(info)
  local use_ui = opts.notify ~= true
    and opts.ui ~= false
    and (opts.ui == true or #vim.api.nvim_list_uis() > 0)
  if not use_ui then
    vim.notify(text, vim.log.levels.INFO)
    return info, text
  end
  local target = {
    bufnr = info.buffer,
    project_root = info.project and info.project.root or nil,
    logs = info.logs,
  }
  local bufnr, winid = open_status_window(text, target)
  if not winid then
    vim.notify(text, vim.log.levels.INFO)
    return info, text, bufnr, winid
  end
  panel_bufnr = bufnr
  panel_subject = {
    bufnr = info.buffer,
    project_root = target.project_root,
    logs = target.logs,
  }
  return info, text, bufnr, winid
end

--- Return known session log paths for the buffer's attached/client project or
--- a project-scoped previous session, if any. Never falls back to an unrelated
--- project's latest session.
--- @param opts table|nil { bufnr = integer }
--- @return table|nil
function M.log_paths(opts)
  opts = opts or {}
  local bufnr = opts.bufnr or current_buffer()
  local ctx = resolve_context(bufnr)
  return ctx.logs
end

--- Open a NetBeans session log. `kind` is one of "messages" (default),
--- "output", or "stderr".
--- @param kind string|nil
--- @param opts table|nil { bufnr = integer, logs = table, ui = boolean, notify = boolean }
--- @return boolean opened
--- @return string|nil path
function M.open_logs(kind, opts)
  opts = opts or {}
  kind = kind or 'messages'
  local mapping = { messages = 'messages', output = 'output', stderr = 'stderr' }
  local field = mapping[kind]
  if not field then
    notify(('unknown log %q (expected messages, output, or stderr)'):format(tostring(kind)), vim.log.levels.ERROR)
    return false, nil
  end
  local logs
  if type(opts.logs) == 'table' then
    logs = opts.logs
  else
    logs = M.log_paths(opts)
  end
  if not logs then
    notify('no NetBeans session logs found yet', vim.log.levels.WARN)
    return false, nil
  end
  local path = logs[field]
  if type(path) ~= 'string' or vim.fn.filereadable(path) ~= 1 then
    notify(('NetBeans %s log is not available yet: %s'):format(kind, tostring(path or 'unknown')), vim.log.levels.WARN)
    return false, path
  end
  local lines = vim.fn.readfile(path)
  if #lines > 2000 then
    local tail = {}
    for index = #lines - 1999, #lines do
      tail[#tail + 1] = lines[index]
    end
    lines = tail
  end
  local header = {
    ('# NetBeans LSP %s log: %s'):format(kind, path),
    '',
  }
  vim.list_extend(header, lines)
  local use_ui = opts.notify ~= true
    and opts.ui ~= false
    and (opts.ui == true or #vim.api.nvim_list_uis() > 0)
  if not use_ui then
    local sample = {}
    for index = math.max(1, #header - 8), #header do
      sample[#sample + 1] = header[index]
    end
    vim.notify(table.concat(sample, '\n'), vim.log.levels.INFO)
    return true, path
  end
  log_seq = log_seq + 1
  local bufnr = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, bufnr, ('netbeans-lsp.nvim-log://%s-%d'):format(kind, log_seq))
  vim.bo[bufnr].bufhidden = 'wipe'
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].buftype = 'nofile'
  vim.bo[bufnr].filetype = 'log'
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, header)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].modified = false
  local ok, winid = pcall(function()
    vim.cmd('botright split')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.api.nvim_win_set_cursor(win, { math.max(1, #header), 0 })
    vim.keymap.set('n', 'q', function()
      if vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end, { buffer = bufnr, nowait = true, silent = true, desc = 'Close NetBeans LSP log' })
    return win
  end)
  if not ok or not winid then
    vim.notify(table.concat(header, '\n'), vim.log.levels.INFO)
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    return false, path
  end
  return true, path
end

return M
