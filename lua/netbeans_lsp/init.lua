local M = {}

local state = require('netbeans_lsp.state')
local progress = require('netbeans_lsp.progress')
local gradle = require('netbeans_lsp.gradle')
local root = require('netbeans_lsp.root')
local config = require('netbeans_lsp.config')
local installer = require('netbeans_lsp.installer')
local commands = require('netbeans_lsp.commands')
local jdk = require('netbeans_lsp.jdk')
local activation = require('netbeans_lsp.activation')
local index = require('netbeans_lsp.index')
local pidfile = require('netbeans_lsp.pidfile')
local maven_integration = require('netbeans_lsp.integrations.maven')
local gradle_integration = require('netbeans_lsp.integrations.gradle')
local conflicts = require('netbeans_lsp.conflicts')
local reload_detection = require('netbeans_lsp.reload')
local archive = require('netbeans_lsp.archive')
local dap_integration = require('netbeans_lsp.integrations.dap')
local refactoring = require('netbeans_lsp.refactoring')

--- Last setup resolution, read by `:checkhealth netbeans-lsp.nvim`.
--- @type table|nil
M.config = nil

local last_setup_opts ---@type table|nil
local skip_auto_install_once = false
local setup_generation = 0
local install_running = false
local latest_pending_opts ---@type table|nil
local latest_pending_generation ---@type number|nil

--- Background queue for Gradle JDK provisioning, joined by Java major version.
--- The single installer task is driven one major at a time; every waiting root
--- callback resumes (or explicitly fails) when its major finishes.
local gradle_jobs = {
  waiters = {},
  queue = {},
  running = nil,
  running_token = nil,
  retry_scheduled = false,
  retry_timer = nil,
  suppress_cancel_notice = false,
}

local function finish_gradle_job(major_key, ok, value)
  local waiters = gradle_jobs.waiters[major_key] or {}
  gradle_jobs.waiters[major_key] = nil
  for _, waiter in ipairs(waiters) do
    vim.schedule(function()
      waiter.callback(ok, value)
    end)
  end
end

local pump_gradle_jobs

local function cancel_gradle_retry_timer()
  if gradle_jobs.retry_timer then
    local timer = gradle_jobs.retry_timer
    gradle_jobs.retry_timer = nil
    pcall(function()
      timer:stop()
    end)
    pcall(function()
      timer:close()
    end)
  end
  gradle_jobs.retry_scheduled = false
end

local function schedule_gradle_retry()
  if gradle_jobs.retry_scheduled then
    return
  end
  gradle_jobs.retry_scheduled = true
  gradle_jobs.retry_timer = vim.defer_fn(function()
    gradle_jobs.retry_timer = nil
    gradle_jobs.retry_scheduled = false
    pump_gradle_jobs()
  end, 200)
end

pump_gradle_jobs = function()
  if gradle_jobs.running then
    return
  end
  while #gradle_jobs.queue > 0 do
    local major_key = table.remove(gradle_jobs.queue, 1)
    local waiters = gradle_jobs.waiters[major_key]
    if waiters and #waiters > 0 then
      if installer.is_installing() then
        table.insert(gradle_jobs.queue, 1, major_key)
        schedule_gradle_retry()
        return
      end
      gradle_jobs.running = major_key
      local job_token = {}
      gradle_jobs.running_token = job_token
      local cfg = waiters[1].cfg
      local major = tonumber(major_key)
      installer.ensure_jdk_async(cfg, { major = major }, function(res, err)
        -- A cancelled previous job may complete after a newer request has been
        -- queued/started for the same major. Ignore stale callbacks entirely.
        if gradle_jobs.running_token ~= job_token then
          return
        end
        gradle_jobs.running = nil
        gradle_jobs.running_token = nil
        if res then
          vim.notify(
            ('NetBeans LSP: Gradle JDK Java %s installed at %s.'):format(major_key, tostring(res.home)),
            vim.log.levels.INFO
          )
          finish_gradle_job(major_key, true, res)
          pump_gradle_jobs()
        elseif err == 'another netbeans-lsp.nvim installation is already in progress' then
          table.insert(gradle_jobs.queue, 1, major_key)
          schedule_gradle_retry()
        elseif err == 'installation cancelled' or err == 'download cancelled' then
          if not gradle_jobs.suppress_cancel_notice then
            vim.notify('NetBeans LSP: Gradle JDK installation cancelled.', vim.log.levels.WARN)
          end
          gradle_jobs.suppress_cancel_notice = false
          cancel_gradle_retry_timer()
          local queued = {}
          for _, key in ipairs(gradle_jobs.queue) do
            queued[#queued + 1] = key
          end
          gradle_jobs.queue = {}
          finish_gradle_job(major_key, false, 'installation cancelled')
          for _, key in ipairs(queued) do
            if key ~= major_key then
              finish_gradle_job(key, false, 'installation cancelled')
            end
          end
        else
          vim.notify(
            ('NetBeans LSP: Gradle JDK Java %s installation failed: %s'):format(
              major_key,
              tostring(err)
            ),
            vim.log.levels.WARN
          )
          finish_gradle_job(major_key, false, err)
          pump_gradle_jobs()
        end
      end)
      return
    end
  end
end

--- @param cfg table
--- @param major integer
--- @param callback fun(ok: boolean, value: any)
local function queue_gradle_jdk_install(cfg, major, callback)
  local key = tostring(major)
  gradle_jobs.suppress_cancel_notice = false
  gradle_jobs.waiters[key] = gradle_jobs.waiters[key] or {}
  table.insert(gradle_jobs.waiters[key], { cfg = cfg, callback = callback })
  local already = gradle_jobs.running == key
  if not already then
    for _, queued in ipairs(gradle_jobs.queue) do
      if queued == key then
        already = true
        break
      end
    end
  end
  if not already then
    table.insert(gradle_jobs.queue, key)
  end
  pump_gradle_jobs()
end

--- Cancel all queued Gradle JDK provisioning waiters and pending retry timer.
--- The active installer task (if any) is cancelled separately by the caller.
--- @return boolean had_jobs
function M.cancel_gradle_jobs()
  cancel_gradle_retry_timer()
  local keys = {}
  if gradle_jobs.running then
    keys[gradle_jobs.running] = true
  end
  for _, key in ipairs(gradle_jobs.queue) do
    keys[key] = true
  end
  for key in pairs(gradle_jobs.waiters) do
    keys[key] = true
  end
  gradle_jobs.queue = {}
  gradle_jobs.running = nil
  gradle_jobs.running_token = nil
  local had_waiters = false
  for key in pairs(keys) do
    local waiters = gradle_jobs.waiters[key]
    if waiters and #waiters > 0 then
      had_waiters = true
    end
    finish_gradle_job(key, false, 'installation cancelled')
  end
  if had_waiters then
    gradle_jobs.suppress_cancel_notice = true
    vim.notify('NetBeans LSP: Gradle JDK provisioning cancelled.', vim.log.levels.WARN)
  end
  return had_waiters
end

local function netbeans_lsp_enabled()
  if type(vim.lsp.is_enabled) == 'function' then
    local ok, enabled = pcall(vim.lsp.is_enabled, 'netbeans')
    return not ok or enabled ~= false
  end
  return true
end

--- @param hook function|function[]|nil
--- @param ... any
local function call_hooks(hook, ...)
  if not hook then
    return
  end
  if type(hook) == 'function' then
    hook(...)
    return
  end
  for _, fn in ipairs(hook) do
    fn(...)
  end
end

--- Configuration from native `vim.lsp.config("netbeans", { ... })` calls is
--- snapshotted so repeated `setup()` calls can preserve it without confusing
--- plugin defaults from the previous setup with native configuration.
local native_snapshot ---@type table|nil
local applied_config ---@type table|nil

--- @return table|nil native stored config
local function current_native_store()
  local store = vim.lsp.config._configs
  if type(store) == 'table' then
    local current = store['netbeans']
    return type(current) == 'table' and current or nil
  end
  local resolved = vim.lsp.config['netbeans']
  return type(resolved) == 'table' and resolved or nil
end

--- Capture native configuration before the first setup, and capture native
--- changes made with `vim.lsp.config("netbeans", ...)` between setups.
--- @return table
local function capture_native_config()
  local current = current_native_store()
  if native_snapshot == nil then
    native_snapshot = current and vim.deepcopy(current) or {}
    return native_snapshot
  end
  if current and applied_config then
    for key, value in pairs(current) do
      local previous = applied_config[key]
      if key == 'handlers' and type(value) == 'table' then
        local previous_handlers = type(previous) == 'table' and previous or {}
        local delta = {}
        for method, handler in pairs(value) do
          if not vim.deep_equal(handler, previous_handlers[method]) then
            delta[method] = vim.deepcopy(handler)
          end
        end
        if next(delta) then
          local merged = vim.deepcopy(native_snapshot.handlers or {})
          native_snapshot.handlers = vim.tbl_deep_extend('force', merged, delta)
        end
      elseif not vim.deep_equal(value, previous) then
        native_snapshot[key] = vim.deepcopy(value)
      end
    end
  end
  return native_snapshot
end

--- Resolve the effective build root that owns a Java buffer, or nil for
--- standalone buffers and buffers that only live in a Git checkout.
--- @param bufnr integer|nil
--- @return string|nil
local function buffer_owner_root(bufnr)
  if type(bufnr) ~= 'number' then
    return nil
  end
  local target = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
  if not vim.api.nvim_buf_is_valid(target) then
    return nil
  end
  local info = root.resolve(target)
  if info and type(info.root) == 'string' and info.root ~= '' and info.kind and info.kind ~= 'git' then
    return activation.canonical(info.root)
  end
  return nil
end

--- @param bufnr integer
--- @param cfg table
--- @return boolean ok
--- @return string|nil owner
local function buffer_owner_trust_ok(bufnr, cfg)
  local owner = buffer_owner_root(bufnr)
  if not owner or activation.get_decision(owner, cfg) == true then
    return true, owner
  end
  return false, owner
end

--- @param bufnr integer|nil
--- @param owner string
--- @return string
local function untrusted_owner_message(bufnr, owner)
  local name = ''
  if type(bufnr) == 'number' and vim.api.nvim_buf_is_valid(bufnr) then
    name = vim.api.nvim_buf_get_name(bufnr)
  end
  return 'NetBeans LSP: refusing to attach Java buffer: project is not trusted: '
    .. tostring(owner)
    .. (name ~= '' and (' (' .. name .. ')') or '')
end

--- @param bufnr integer|nil
--- @param owner string
local function notify_untrusted_owner(bufnr, owner)
  vim.notify(untrusted_owner_message(bufnr, owner), vim.log.levels.WARN)
end

--- Collect canonical project/workspace roots from an actual launch config.
--- @param launch_config table|nil
--- @return string[]
local function launch_config_roots(launch_config)
  launch_config = type(launch_config) == 'table' and launch_config or {}
  local roots = {}
  local seen = {}
  local function add(path)
    if type(path) == 'string' and path ~= '' then
      local canonical = activation.canonical(path)
      if not seen[canonical] then
        seen[canonical] = true
        roots[#roots + 1] = canonical
      end
    end
  end
  if type(launch_config.root_dir) == 'string' and launch_config.root_dir ~= '' then
    add(launch_config.root_dir)
  elseif type(launch_config.cmd_cwd) == 'string' then
    add(launch_config.cmd_cwd)
  end
  if type(launch_config.workspace_folders) == 'table' then
    for _, path in ipairs(activation.workspace_folder_paths(launch_config.workspace_folders)) do
      add(path)
    end
  end
  local live = vim.lsp.config['netbeans']
  if type(live) == 'table' and type(live.workspace_folders) == 'table' then
    for _, path in ipairs(activation.workspace_folder_paths(live.workspace_folders)) do
      add(path)
    end
  end
  return roots
end

--- @param roots string[]
--- @param cfg table|nil
--- @return string|nil
local function first_untrusted_root(roots, cfg)
  for _, path in ipairs(roots) do
    if activation.get_decision(path, cfg) ~= true then
      return path
    end
  end
  return nil
end

--- Final synchronous trust gate executed at client creation. It validates the
--- actual launch configuration workspace folders (including mutable native
--- config merged after setup) as well as the launch root.
--- @param cfg table resolved setup options
--- @param launch_config table|nil
--- @return string|nil denial message
local function launch_config_trust_denial(cfg, launch_config)
  local denied = first_untrusted_root(launch_config_roots(launch_config), cfg)
  if denied then
    return 'NetBeans LSP: refusing to start untrusted project/workspace: ' .. tostring(denied)
  end
  return nil
end

--- Abort a client launch in the cmd() callback. Neovim 0.13+ treats a nil
--- return as "do not start", while Neovim 0.12 does not check the return value
--- and leaves a half-created client with a nil rpc. Raising on 0.12 is caught
--- by vim.lsp.start() around client creation, so no client is registered or
--- attached and the launch is refused cleanly.
--- @param message string
--- @return nil
local function abort_client_start(message)
  if vim.fn.has('nvim-0.13') == 1 then
    vim.notify(message, vim.log.levels.WARN)
    return nil
  end
  error(message, 0)
end

--- @param err string|nil
local function notify_index_cache_error(err)
  vim.schedule(function()
    vim.notify(
      'NetBeans LSP: persistent index cache is not writable for this session: ' .. tostring(err),
      vim.log.levels.WARN
    )
  end)
end

--- Record the real server writer pid for persistent index ownership.
--- @param handle table|nil
--- @param pid integer|nil
--- @return boolean
local function apply_writer_pid(handle, pid)
  if type(handle) ~= 'table' or handle.released then
    return false
  end
  local called_ok, writer_ok, writer_err = pcall(index.set_writer, handle, pid)
  if not called_ok then
    writer_err = writer_ok
    writer_ok = false
  end
  if not writer_ok then
    notify_index_cache_error(writer_err)
  end
  return writer_ok
end

--- Return the actual writer pid exposed by the Neovim 0.13 transport handle.
--- @param rpc table
--- @return integer|nil
local function transport_writer_pid(rpc)
  local transport = type(rpc) == 'table' and rpc.transport or nil
  if type(transport) == 'table' and type(transport.sysobj) == 'table' then
    local pid = tonumber(transport.sysobj.pid)
    if pid and pid > 0 then
      return pid
    end
  end
  return nil
end

--- Match Neovim's `lsp._get_workspace_folders()` conversion.
--- @param launch_config table
--- @return table[]|nil
local function launch_config_workspace_folders(launch_config)
  if type(launch_config) ~= 'table' then
    return nil
  end
  local folders = launch_config.workspace_folders or launch_config.root_dir
  if type(folders) == 'table' then
    return folders
  end
  if type(folders) == 'string' then
    return {
      {
        uri = vim.uri_from_fname(folders),
        name = folders,
      },
    }
  end
  return nil
end

--- Default Neovim reuse semantics, replicated here so the plugin can wrap and
--- preserve an explicit user reuse predicate. In the no-folders branch Neovim
--- checks the existing client's original config (not its mutable runtime
--- workspace_folders list).
--- @param client table
--- @param launch_config table
--- @return boolean
local function default_reuse_client(client, launch_config)
  if client.name ~= launch_config.name or client:is_stopped() then
    return false
  end
  local folders = launch_config_workspace_folders(launch_config)
  if not folders or not next(folders) then
    local client_folders = nil
    if type(client.config) == 'table' then
      client_folders = launch_config_workspace_folders(client.config)
    end
    return not client_folders or not next(client_folders)
  end
  local existing = {}
  for _, folder in ipairs(client.workspace_folders or {}) do
    if type(folder) == 'table' and type(folder.uri) == 'string' then
      existing[folder.uri] = true
    end
  end
  for _, folder in ipairs(folders) do
    local uri = type(folder) == 'table' and folder.uri or nil
    if type(uri) ~= 'string' or not existing[uri] then
      return false
    end
  end
  return true
end

--- Resolver factory for the Gradle runtime JDK used by the NetBeans importer.
--- Resolution is filesystem-only (never downloads synchronously). Root
--- provisioning is handled by the deferred root_dir callback below.

--- @param cfg table resolved setup options
--- @return fun(root: string|nil): table|nil
function M._gradle_jdk_resolver(cfg)
  return gradle.runtime_resolver(cfg, { ensure = false })
end

--- Return the Gradle JDK major that must be provisioned before starting the
--- project's NetBeans client, or nil when no deferred provisioning is needed.
--- @param cfg table resolved setup options
--- @param project_root string|nil
--- @return integer|nil
function M._gradle_jdk_needed_major(cfg, project_root)
  if cfg.gradle_jdk ~= nil then
    return nil
  end
  if not jdk.is_gradle_root(project_root) then
    return nil
  end
  if gradle.project_hint(project_root) == 'default_platform' then
    return nil
  end
  local resolution = gradle.resolve_runtime(cfg, project_root, { ensure = false })
  if not resolution or not resolution.error or not resolution.requested_major then
    return nil
  end
  local jdk_auto = cfg.auto_install ~= false
    and (type(cfg.jdk) ~= 'table' or cfg.jdk.auto_install ~= false)
  if not jdk_auto then
    return nil
  end
  local major = resolution.requested_major
  local wrapper_min = resolution.wrapper_min
  local wrapper_max = resolution.wrapper_max
  if wrapper_min and major < wrapper_min then
    return nil
  end
  if wrapper_max and major > wrapper_max then
    return nil
  end
  return major
end

--- @param opts table
function M.setup(opts)
  -- Every setup() call invalidates pending asynchronous completions from older
  -- configurations. A repeat setup that still needs the in-flight install
  -- records itself as the latest configuration to apply once install finishes.
  setup_generation = setup_generation + 1
  local generation = setup_generation
  latest_pending_opts = nil
  latest_pending_generation = nil
  local cfg, cfg_err, saved = config.resolve_setup(opts)
  local wizard = require('netbeans_lsp.wizard')
  wizard.close()
  if cfg then
    opts = vim.deepcopy(opts or {})
    local function open()
      wizard.open(opts, cfg, saved, function() M.setup(opts) end)
    end
    vim.api.nvim_create_user_command('NbSetup', open, { desc = 'Configure NetBeans LSP' })
    if not cfg_err and not saved and (cfg.wizard == true or not next(opts)) and #vim.api.nvim_list_uis() > 0 then
      vim.schedule(function()
        if generation == setup_generation then open() end
      end)
      return
    end
  end
  if cfg_err then
    maven_integration.setup(nil)
    gradle_integration.setup(nil)
    dap_integration.setup(nil)
    conflicts.setup(nil)
    reload_detection.setup(nil)
    M.config = { setup_error = cfg_err }
    vim.notify('NetBeans LSP: ' .. tostring(cfg_err), vim.log.levels.ERROR)
    return
  end
  last_setup_opts = opts
  local launcher_arg = cfg.launcher

  M.config = {
    launcher = nil,
    launcher_arg = launcher_arg,
    launcher_source = nil,
    jdk_home = nil,
    jdk_source = nil,
    jdk_info = nil,
    jdk_notes = nil,
    gradle_jdk = cfg.gradle_jdk,
    progress = cfg.progress ~= false,
    lsp = cfg.lsp or {},
    profile = cfg.profile,
    features = vim.deepcopy(cfg.features),
    options = cfg,
  }
  commands.setup(M.config)
  progress.setup({ progress = cfg.progress ~= false })
  maven_integration.setup(cfg)
  gradle_integration.setup(cfg)
  dap_integration.setup(cfg)
  conflicts.setup(cfg)
  reload_detection.setup(cfg)

  local explicit_launcher = (launcher_arg ~= nil and launcher_arg ~= '')
    or (vim.env.NETBEANS_LSP and vim.env.NETBEANS_LSP ~= '')
  local found, find_err = installer.find_launcher(cfg, {})
  local server_jdk = jdk.resolve_server(cfg)
  if server_jdk.error then
    M.config.setup_error = server_jdk.error
    M.config.jdk_source = server_jdk.source
    vim.notify('NetBeans LSP: ' .. server_jdk.error, vim.log.levels.ERROR)
    return
  end
  M.config.jdk_notes = server_jdk.notes
  if server_jdk.home then
    M.config.jdk_home = server_jdk.home
    M.config.jdk_source = server_jdk.source
    M.config.jdk_info = server_jdk.info
    M.config.jdk_major = server_jdk.major
  else
    M.config.jdk_missing = true
    M.config.jdk_missing_major = server_jdk.min_major
  end

  if not found and explicit_launcher then
    local message = find_err or 'NetBeans LSP launcher not found.'
    M.config.setup_error = message
    vim.notify('NetBeans LSP: ' .. message, vim.log.levels.ERROR)
    return
  end

  local launcher_bundle_ok = false
  local detected_bundle_info
  if found then
    if found.managed == true then
      launcher_bundle_ok = true
    else
      detected_bundle_info = installer.validate_bundle(found.launcher)
      launcher_bundle_ok = detected_bundle_info ~= nil
    end
  end
  local auto_install_allowed = cfg.auto_install ~= false and not skip_auto_install_once
  local jdk_auto_allowed = auto_install_allowed
    and (type(cfg.jdk) ~= 'table' or cfg.jdk.auto_install ~= false)
  local need_netbeans = not found and auto_install_allowed and cfg.netbeans.auto_install ~= false
  local need_jdk = server_jdk.missing == true
    and jdk_auto_allowed
    and (not found or launcher_bundle_ok)

  if need_netbeans or need_jdk then
    local pending_opts = vim.deepcopy(last_setup_opts or {})
    M.config.setup_pending = true
    if install_running then
      latest_pending_opts = pending_opts
      latest_pending_generation = generation
      return
    end
    install_running = true
    local function complete_install(install_err)
      install_running = false
      local function report_install_error(err)
        local message = err
          or (need_netbeans and 'NetBeans LSP launcher not found.' or 'Compatible server JDK not found.')
        M.config.setup_pending = false
        M.config.setup_error = message
        vim.notify(
          'NetBeans LSP: ' .. message,
          err == 'installation cancelled' and vim.log.levels.WARN or vim.log.levels.ERROR
        )
      end
      local function apply_setup(next_opts)
        -- Both components are installed; never start another background
        -- install from this callback if resolution still fails.
        local previous_skip = skip_auto_install_once
        skip_auto_install_once = true
        local ok, setup_result = pcall(M.setup, next_opts)
        skip_auto_install_once = previous_skip
        if not ok then
          M.config.setup_pending = false
          M.config.setup_error = tostring(setup_result)
          vim.notify('NetBeans LSP: ' .. tostring(setup_result), vim.log.levels.ERROR)
        end
      end
      if setup_generation ~= generation then
        if latest_pending_generation == setup_generation and latest_pending_opts ~= nil then
          local next_opts = latest_pending_opts
          latest_pending_opts = nil
          latest_pending_generation = nil
          if not install_err then
            apply_setup(next_opts)
          else
            report_install_error(install_err)
          end
        end
        return
      end
      if not install_err then
        apply_setup(pending_opts)
      else
        report_install_error(install_err)
      end
    end
    local function ensure_jdk_step()
      if need_jdk then
        installer.ensure_server_jdk_async(cfg, {}, function(_, jdk_err)
          complete_install(jdk_err)
        end)
      else
        complete_install(nil)
      end
    end
    if need_netbeans then
      installer.ensure_netbeans_async(cfg, {}, function(_, nb_err)
        if nb_err then
          complete_install(nb_err)
        else
          ensure_jdk_step()
        end
      end)
    else
      ensure_jdk_step()
    end
    return
  end

  if not found then
    local message = 'NetBeans LSP launcher not found. Run :NbInstall or set launcher to the executable from the Apache NetBeans server bundle.'
    M.config.setup_error = message
    vim.notify('NetBeans LSP: ' .. message, vim.log.levels.ERROR)
    return
  end
  local launcher = found.launcher
  local launcher_source = found.source
  local launcher_managed = found.managed == true
  local launcher_version = found.version
  local launcher_bundle = found.bundle_root or (detected_bundle_info and detected_bundle_info.root) or nil
  if not launcher_version and launcher_bundle then
    launcher_version = installer.detect_version(launcher_bundle)
  end
  M.config.launcher = launcher
  M.config.launcher_source = launcher_source
  M.config.launcher_managed = launcher_managed
  M.config.launcher_version = launcher_version
  M.config.launcher_bundle = launcher_bundle
  local jdk_home = M.config.jdk_home
  local jdk_source = M.config.jdk_source
  local jdk_info = M.config.jdk_info

  local lsp_opts = cfg.lsp or {}
  local native = capture_native_config()

  local user_on_init = lsp_opts.on_init
  if user_on_init == nil then
    user_on_init = native.on_init
  end
  local user_on_exit = lsp_opts.on_exit
  if user_on_exit == nil then
    user_on_exit = native.on_exit
  end
  local user_root_dir = lsp_opts.root_dir
  local user_root_markers = lsp_opts.root_markers

  local defaults = {
    cmd = function(dispatchers, config)
      if type(config) == 'table' and config._netbeans_lsp_denied_owner then
        local denied = config._netbeans_lsp_denied_owner
        return abort_client_start(untrusted_owner_message(denied.bufnr, denied.root))
      end
      if type(config) == 'table' and config._netbeans_lsp_denied_root then
        return abort_client_start(
          'NetBeans LSP: refusing to start untrusted project/workspace: '
            .. tostring(config._netbeans_lsp_denied_root)
        )
      end
      local denied_message = launch_config_trust_denial(cfg, config)
      if denied_message then
        return abort_client_start(denied_message)
      end
      local root_dir = config.root_dir or config.cmd_cwd
      local session = state.new_launch(root_dir, config)
      session.launcher = launcher
      session.launcher_source = launcher_source
      session.launcher_version = launcher_version
      session.launcher_bundle = launcher_bundle
      session.jdk_home = jdk_home
      session.jdk_source = jdk_source
      session.jdk_info = jdk_info
      -- Persistent cache ownership relies on the spawned process being a
      -- detached process-group leader whose lifetime/group can be tracked. A
      -- non-detached launch can leave a child writer alive after the launcher
      -- pid disappears, so such sessions always use an isolated cache.
      local effective_detached = config.detached
      if effective_detached == nil then
        effective_detached = vim.fn.has('win32') == 0
      end
      -- Socket-mode (dap) processes are jobstart children without the
      -- detached writer-group guarantee, so they always use an isolated
      -- cache (decided before acquire; falls back safely if socket spawn
      -- later fails and stdio is used instead).
      local socket_intent = dap_integration.socket_enabled(cfg)
      if socket_intent then
        effective_detached = false
      end
      local index_handle, index_reason
      if not effective_detached then
        index_handle, index_reason = nil,
          socket_intent and 'socket transport (dap) uses isolated cache' or 'non-detached launch uses isolated cache'
      else
        index_handle, index_reason = index.acquire(root_dir, {
          cfg = cfg,
          netbeans_version = launcher_version,
          launcher = launcher,
        })
      end
      if index_handle then
        local linked, link_err = index.attach_session(index_handle, session)
        if linked then
          session.persistent_index = true
        else
          index.release(index_handle)
          session.index_mode = 'isolated'
          session.index_reason = link_err or 'could not link persistent cache'
        end
      else
        session.index_mode = 'isolated'
        session.index_reason = index_reason or 'unavailable'
      end
      local gradle_jdk_setting = cfg.gradle_jdk
      if gradle_jdk_setting == nil then
        gradle_jdk_setting = M._gradle_jdk_resolver(cfg)
      end
      session.gradle = gradle.prepare(session, root_dir, gradle_jdk_setting)
      if session.gradle and session.gradle.error then
        local message = session.gradle.error
        vim.schedule(function()
          vim.notify('NetBeans LSP: ' .. message, vim.log.levels.WARN)
        end)
      end

      -- DAP (Milestone 4): when the dap feature is enabled and nvim-dap is
      -- installed, run the server over sockets with the embedded NetBeans
      -- debug adapter in the same process. Falls back to stdio on failure.
      local userdir_before_socket = session.userdir
      if dap_integration.socket_enabled(cfg) then
        local socket_rpc, socket_err = dap_integration.socket_rpc(session, launcher, jdk_home, dispatchers, config)
        if socket_rpc then
          if session.index then
            local called_ok, writer_ok, writer_err =
              pcall(index.set_writer, session.index, session.job_pid)
            if not called_ok then
              writer_err = writer_ok
              writer_ok = false
            end
            if not writer_ok then
              vim.schedule(function()
                vim.notify(
                  'NetBeans LSP: persistent index cache is not writable for this session: '
                    .. tostring(writer_err),
                  vim.log.levels.WARN
                )
              end)
            end
          end
          return socket_rpc
        end
        vim.schedule(function()
          vim.notify(
            'NetBeans LSP: socket transport unavailable, falling back to stdio: ' .. tostring(socket_err),
            vim.log.levels.WARN
          )
        end)
        -- A failed socket attempt may have minted a fresh userdir (when
        -- its process group could not be confirmed gone): regenerate the
        -- Gradle settings there and build the stdio argv from it below.
        if session.userdir ~= userdir_before_socket then
          session.gradle = gradle.prepare(session, root_dir, gradle_jdk_setting)
        end
      end

      local cmd = {
        launcher,
        '--nogui',
        '--nosplash',
        '-J-Dorg.netbeans.CLIHandler.server=false',
        '--modules',
        '--direct-disable',
        'org.netbeans.modules.nbcode.integration.java',
        '--start-java-language-server=stdio',
        '--userdir',
        session.userdir,
      }
      if jdk_home then
        vim.list_extend(cmd, { '--jdkhome', jdk_home })
      end

      local spawn_cmd = cmd
      if vim.fn.has('win32') == 0 then
        -- Keep the launcher's stderr next to the session's other logs so an
        -- early JVM/launcher failure is diagnosable from :checkhealth. The
        -- wrapper publishes its own pid atomically before exec so Neovim 0.12
        -- can track the actual persistent-index writer without transport
        -- access, and refuses to start if publication fails.
        if session.pid_file then
          pcall(os.remove, session.pid_file)
          pcall(os.remove, session.pid_file .. '.tmp')
        end
        spawn_cmd = pidfile.wrap_command(session.stderr_log, session.pid_file, cmd)
      end
      session.server_cmd = cmd

      local ok_start, rpc = pcall(vim.lsp.rpc.start, spawn_cmd, dispatchers, {
        cwd = config.cmd_cwd or config.root_dir,
        env = config.cmd_env,
        detached = config.detached,
      })
      if not ok_start then
        index.release_session(session)
        error(rpc)
      end
      if not rpc then
        index.release_session(session)
        return nil
      end
      if session.index then
        index.expect_writer(session.index)
        local handle = session.index
        local pid = transport_writer_pid(rpc)
        if pid then
          apply_writer_pid(handle, pid)
        elseif type(session.pid_file) == 'string' and session.pid_file ~= '' and vim.fn.has('win32') == 0 then
          session.stop_pid_watch = pidfile.watch(session.pid_file, {
            on_pid = function(found_pid)
              if not handle.released then
                apply_writer_pid(handle, found_pid)
              end
            end,
            on_timeout = function()
              if not handle.released then
                notify_index_cache_error('server process id was not published')
              end
            end,
          })
        else
          apply_writer_pid(handle, nil)
        end
      end
      return rpc
    end,
    filetypes = { 'java' },
    exit_timeout = 3000,
  }

  -- Root selection precedence: opts.lsp supersedes native config, native
  -- root_dir/root_markers are preserved over the plugin's default resolver.
  local allowed_filetypes = { 'java' }
  local function root_continuation_ok(bufnr)
    if setup_generation ~= generation then
      return false
    end
    if not netbeans_lsp_enabled() then
      return false
    end
    if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
      return false
    end
    if vim.bo[bufnr].buftype ~= '' then
      return false
    end
    return vim.tbl_contains(allowed_filetypes, vim.bo[bufnr].filetype)
  end
  local function provision_and_forward(bufnr, on_dir, project_root, forward_root, validate)
    project_root = activation.canonical(project_root)
    if forward_root ~= nil then
      forward_root = activation.canonical(forward_root)
    end
    local function current_trusted_roots()
      local roots = { project_root }
      local seen = { [project_root] = true }
      local function add(path)
        if type(path) == 'string' and path ~= '' then
          local canonical = activation.canonical(path)
          if not seen[canonical] then
            seen[canonical] = true
            roots[#roots + 1] = canonical
          end
        end
      end
      add(buffer_owner_root(bufnr))
      for _, path in ipairs(activation.current_workspace_paths()) do
        add(path)
      end
      return roots
    end
    local function start_after_trust()
      if not netbeans_lsp_enabled() then
        return
      end
      if not activation.all_trusted(current_trusted_roots(), cfg) then
        return
      end
      local major = M._gradle_jdk_needed_major(cfg, project_root)
      if not major then
        on_dir(forward_root)
        return
      end
      local buf_name = vim.api.nvim_buf_get_name(bufnr)
      queue_gradle_jdk_install(cfg, major, function(ok)
        if not ok then
          return
        end
        if not root_continuation_ok(bufnr) then
          return
        end
        if not activation.all_trusted(current_trusted_roots(), cfg) then
          return
        end
        if vim.api.nvim_buf_get_name(bufnr) ~= buf_name then
          return
        end
        if validate and not validate() then
          return
        end
        on_dir(forward_root)
      end)
    end

    local trusted_roots = current_trusted_roots()
    local target_buf = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
    local entered_generation = setup_generation
    local entered_valid = vim.api.nvim_buf_is_valid(target_buf)
    local entered_name = entered_valid and vim.api.nvim_buf_get_name(target_buf) or ''
    local in_call = true
    activation.ensure_trusted_roots(trusted_roots, cfg, function(trusted)
      local delayed = not in_call
      if not trusted then
        return
      end
      if delayed then
        if setup_generation ~= entered_generation then
          return
        end
        if not netbeans_lsp_enabled() then
          return
        end
        if not activation.all_trusted(current_trusted_roots(), cfg) then
          return
        end
        if
          not entered_valid
          or not vim.api.nvim_buf_is_valid(target_buf)
          or not vim.api.nvim_buf_is_loaded(target_buf)
        then
          return
        end
        if vim.bo[target_buf].buftype ~= '' then
          return
        end
        if not vim.tbl_contains(allowed_filetypes, vim.bo[target_buf].filetype) then
          return
        end
        if vim.api.nvim_buf_get_name(target_buf) ~= entered_name then
          return
        end
        if validate and not validate() then
          return
        end
      end
      start_after_trust()
    end)
    in_call = false
  end

  local function forward_nil_root(bufnr, on_dir)
    local target_buf = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
    local function current_owner_roots()
      local roots = {}
      local seen = {}
      local function add(path)
        if type(path) == 'string' and path ~= '' then
          local canonical = activation.canonical(path)
          if not seen[canonical] then
            seen[canonical] = true
            roots[#roots + 1] = canonical
          end
        end
      end
      add(buffer_owner_root(target_buf))
      for _, path in ipairs(activation.current_workspace_paths()) do
        add(path)
      end
      return roots
    end
    local roots = current_owner_roots()
    if #roots == 0 then
      on_dir(nil)
      return
    end
    local entered_generation = setup_generation
    local entered_valid = vim.api.nvim_buf_is_valid(target_buf)
    local entered_name = entered_valid and vim.api.nvim_buf_get_name(target_buf) or ''
    local in_call = true
    activation.ensure_trusted_roots(roots, cfg, function(trusted)
      local delayed = not in_call
      if not trusted then
        return
      end
      if delayed then
        if setup_generation ~= entered_generation then
          return
        end
        if not netbeans_lsp_enabled() then
          return
        end
        if not activation.all_trusted(current_owner_roots(), cfg) then
          return
        end
        if entered_valid then
          if not vim.api.nvim_buf_is_valid(target_buf) or not vim.api.nvim_buf_is_loaded(target_buf) then
            return
          end
          if vim.bo[target_buf].buftype ~= '' then
            return
          end
          if not vim.tbl_contains(allowed_filetypes, vim.bo[target_buf].filetype) then
            return
          end
          if vim.api.nvim_buf_get_name(target_buf) ~= entered_name then
            return
          end
        end
      else
        if not activation.all_trusted(current_owner_roots(), cfg) then
          return
        end
      end
      on_dir(nil)
    end)
    in_call = false
  end
  local function make_markers_root_dir(markers)
    return function(bufnr, on_dir)
      local found = vim.fs.root(bufnr, markers)
      if type(found) ~= 'string' or found == '' then
        forward_nil_root(bufnr, on_dir)
        return
      end
      local project_root = activation.canonical(found)
      provision_and_forward(bufnr, on_dir, project_root, found, function()
        local again = vim.fs.root(bufnr, markers)
        return type(again) == 'string' and activation.canonical(again) == project_root
      end)
    end
  end
  local function wrap_configured_root_dir(configured, fallback_markers)
    if type(configured) == 'string' then
      return function(bufnr, on_dir)
        local project_root = activation.canonical(vim.fn.expand(configured))
        provision_and_forward(bufnr, on_dir, project_root, configured, function()
          return true
        end)
      end
    elseif type(configured) == 'function' then
      return function(bufnr, on_dir)
        local target_buf = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
        local entered_valid = vim.api.nvim_buf_is_valid(target_buf)
        local entered_name = entered_valid and vim.api.nvim_buf_get_name(target_buf) or ''
        local in_call = true
        local function handle_result(resolved_root, delayed)
          if delayed then
            if setup_generation ~= generation then
              return
            end
            if not netbeans_lsp_enabled() then
              return
            end
            if not entered_valid or not root_continuation_ok(target_buf) then
              return
            end
            if vim.api.nvim_buf_get_name(target_buf) ~= entered_name then
              return
            end
          end
          if resolved_root == nil or resolved_root == '' then
            if fallback_markers ~= nil then
              local marker_root = vim.fs.root(bufnr, fallback_markers)
              if type(marker_root) == 'string' and marker_root ~= '' then
                local project_root = activation.canonical(marker_root)
                provision_and_forward(target_buf, on_dir, project_root, nil, function()
                  local again = vim.fs.root(bufnr, fallback_markers)
                  return type(again) == 'string' and activation.canonical(again) == project_root
                end)
                return
              end
            end
            forward_nil_root(target_buf, on_dir)
            return
          end
          local project_root = activation.canonical(resolved_root)
          provision_and_forward(target_buf, on_dir, project_root, resolved_root, function()
            return true
          end)
        end
        local ok, err = pcall(configured, bufnr, function(resolved_root)
          if in_call then
            handle_result(resolved_root, false)
            return
          end
          -- Delayed callbacks may arrive in a libuv fast event; schedule the
          -- entire validation/preflight/forwarding handler on the main loop
          -- and re-check generation/buffer identity when it executes.
          vim.schedule(function()
            handle_result(resolved_root, true)
          end)
        end)
        in_call = false
        if not ok then
          error(err)
        end
      end
    end
    return configured
  end

  local root_dir, root_markers, root_policy
  if user_root_dir ~= nil then
    root_dir = wrap_configured_root_dir(user_root_dir, user_root_markers)
    root_markers = user_root_markers
    root_policy = { mode = 'root_dir', root_dir = user_root_dir, source = 'lsp.root_dir' }
  elseif user_root_markers ~= nil then
    root_markers = user_root_markers
    root_dir = make_markers_root_dir(root_markers)
    root_policy = { mode = 'root_markers', root_markers = root_markers, source = 'lsp.root_markers' }
  elseif native.root_dir ~= nil then
    root_dir = wrap_configured_root_dir(native.root_dir, native.root_markers)
    root_markers = native.root_markers
    root_policy = { mode = 'root_dir', root_dir = native.root_dir, source = 'native root_dir' }
  elseif native.root_markers ~= nil then
    root_markers = native.root_markers
    root_dir = make_markers_root_dir(root_markers)
    root_policy = { mode = 'root_markers', root_markers = root_markers, source = 'native root_markers' }
  else
    root_dir = function(bufnr, on_dir)
      local resolved = root.resolve(bufnr)
      local project_root = resolved.root
      if not project_root then
        forward_nil_root(bufnr, on_dir)
        return
      end
      project_root = activation.canonical(project_root)
      provision_and_forward(bufnr, on_dir, project_root, project_root, function()
        local again = root.resolve(bufnr).root
        return type(again) == 'string' and activation.canonical(again) == project_root
      end)
    end
    root_policy = { mode = 'default', source = 'build markers' }
  end
  M.config.root_policy = root_policy

  -- Handler precedence: plugin defaults, then native overrides, then opts.lsp.
  local handlers = vim.deepcopy(progress.handlers())
  handlers = vim.tbl_extend('force', handlers, refactoring.handlers())
  local function resolve_archive_opts()
    local homes = {}
    local seen = {}
    local function add(home)
      if type(home) == 'string' and home ~= '' and not seen[home] then
        seen[home] = true
        homes[#homes + 1] = home
      end
    end
    add(jdk_home)
    if type(cfg.archive) == 'table' and type(cfg.archive.jdk_homes) == 'table' then
      for _, home in ipairs(cfg.archive.jdk_homes) do
        add(home)
      end
    end
    add(vim.env.JAVA_HOME)
    return { jdk_homes = homes }
  end
  if type(cfg.archive) ~= 'table' or cfg.archive.enabled ~= false then
    handlers['textDocument/definition'] = archive.make_handler(resolve_archive_opts)
    -- Neovim 0.13's vim.lsp.buf.definition() bypasses client.handlers, so
    -- native jumps into archive URIs are loaded by buffer hooks instead.
    archive.setup_autocmds(resolve_archive_opts)
  else
    archive.setup_autocmds(nil)
  end
  if type(native.handlers) == 'table' then
    handlers = vim.tbl_deep_extend('force', handlers, vim.deepcopy(native.handlers))
  end
  if type(lsp_opts.handlers) == 'table' then
    handlers = vim.tbl_deep_extend('force', handlers, vim.deepcopy(lsp_opts.handlers))
  end

  -- Observe NetBeans' indexing-complete notification independently of the UI
  -- handlers users can override. The wrapper preserves the original handler's
  -- call and return semantics (including multiple returns) and never mutates
  -- its params/context.
  local function observe_cache_completion(ctx, params)
    local text = type(params) == 'table' and params.message or nil
    if type(text) ~= 'string' or not text:find('Indexing completed', 1, true) then
      return
    end
    local client_id = type(ctx) == 'table' and ctx.client_id or nil
    local session = client_id and (state.for_client(client_id) or state.pending_session(client_id)) or nil
    if session and type(session.on_indexed) == 'function' then
      pcall(session.on_indexed, client_id, text)
    end
  end
  local CACHE_OBSERVED_METHODS = {
    'window/showStatusBarMessage',
    'window/showMessage',
    'window/showMessageRequest',
  }
  local wrapped_cache_handlers = {}
  local function wrap_cache_observed_handler(original)
    local wrapper = function(err, params, ctx, ...)
      observe_cache_completion(ctx, params)
      if type(original) == 'function' then
        return original(err, params, ctx, ...)
      end
    end
    wrapped_cache_handlers[wrapper] = true
    return wrapper
  end
  for _, method in ipairs(CACHE_OBSERVED_METHODS) do
    handlers[method] = wrap_cache_observed_handler(handlers[method])
  end

  local function filter_untrusted_client_buffers(client)
    local attached = client and client.attached_buffers
    if type(attached) ~= 'table' then
      return
    end
    local buffers = {}
    for bufnr in pairs(attached) do
      buffers[#buffers + 1] = bufnr
    end
    if #buffers == 0 then
      return
    end
    local removed = false
    for _, bufnr in ipairs(buffers) do
      local ok, owner = buffer_owner_trust_ok(bufnr, cfg)
      if not ok then
        attached[bufnr] = nil
        removed = true
        notify_untrusted_owner(bufnr, owner)
      end
    end
    if removed and next(attached) == nil then
      vim.schedule(function()
        local live = vim.lsp.get_client_by_id(client.id)
        if live == client and not client:is_stopped() and next(client.attached_buffers or {}) == nil then
          client:stop()
        end
      end)
    end
  end

  local on_init = function(client, init_result)
    -- Also wrap handlers attached to the actual client: native config can be
    -- mutated after setup(), replacing our config-level wrapper. This keeps
    -- cache readiness observation independent while preserving the effective
    -- user handler's call/return semantics.
    if type(client.handlers) == 'table' then
      for _, method in ipairs(CACHE_OBSERVED_METHODS) do
        local current = client.handlers[method]
        if type(current) == 'function' and not wrapped_cache_handlers[current] then
          client.handlers[method] = wrap_cache_observed_handler(current)
        end
      end
    end
    filter_untrusted_client_buffers(client)
    state.attach_client(client)
    progress.attach(client)
    call_hooks(user_on_init, client, init_result)
  end
  local on_exit = function(code, signal, client_id)
    -- If the process exited before initialize/handshake, state.attach_client
    -- never ran; record its exit and release the persistent cache lock bound to
    -- the launch config. Initialized sessions are handled via state below.
    local ok_client, client = pcall(vim.lsp.get_client_by_id, client_id)
    local client_config = ok_client and client and client.config
    if type(client_config) == 'table' and client_config._netbeans_lsp_session then
      local session = client_config._netbeans_lsp_session
      client_config._netbeans_lsp_session = nil
      if session.index then
        pcall(index.mark_exit, session.index, code, signal)
      end
      index.release_session(session)
    end
    local attached_session = state.for_client(client_id)
    if attached_session and attached_session.index then
      pcall(index.mark_exit, attached_session.index, code, signal)
    end
    progress.detach(client_id)
    state.detach_client(client_id)
    call_hooks(user_on_exit, code, signal, client_id)
  end

  local overrides = vim.deepcopy(lsp_opts)
  overrides.root_dir = nil
  overrides.root_markers = nil
  overrides.on_init = nil
  overrides.on_exit = nil
  overrides.handlers = nil

  local base = vim.deepcopy(native)
  base.root_dir = nil
  base.root_markers = nil
  base.on_init = nil
  base.on_exit = nil
  base.handlers = nil

  local final = vim.tbl_deep_extend('force', base, defaults, overrides)
  final.root_dir = root_dir
  final.root_markers = root_markers
  final.on_init = on_init
  final.on_exit = on_exit
  final.handlers = handlers
  local user_reuse_client = final.reuse_client
  final.reuse_client = function(client, launch_config, bufnr)
    if launch_config._netbeans_lsp_denied_owner or launch_config._netbeans_lsp_denied_root then
      return false
    end
    local owner_ok, owner = buffer_owner_trust_ok(bufnr, cfg)
    if not owner_ok then
      launch_config._netbeans_lsp_denied_owner = { bufnr = bufnr, root = owner }
      return false
    end
    local denied = first_untrusted_root(launch_config_roots(launch_config), cfg)
    if denied then
      launch_config._netbeans_lsp_denied_root = denied
      return false
    end
    if type(user_reuse_client) == 'function' then
      return user_reuse_client(client, launch_config, bufnr)
    end
    return default_reuse_client(client, launch_config)
  end
  if type(final.filetypes) == 'string' then
    allowed_filetypes = { final.filetypes }
  elseif type(final.filetypes) == 'table' then
    allowed_filetypes = final.filetypes
  end
  vim.lsp.config['netbeans'] = final
  applied_config = final
  vim.lsp.enable('netbeans')
  activation.setup(cfg, function(project_root, _, _cfg, done, allowed)
    return M._start_project_after_preflight(project_root, cfg, done, allowed)
  end, root_policy)
end

--- Run shared Gradle runtime preflight before a background project start,
--- then start the client. Retains the activation pending identity via the
--- done callback until provisioning finishes.
--- @param project_root string
--- @param cfg table
--- @param done fun(started: boolean, err: string|nil)
--- @param allowed fun(): boolean|nil
--- @return string|boolean
function M._start_project_after_preflight(project_root, cfg, done, allowed)
  local canonical = activation.canonical(project_root)
  local base = vim.lsp.config['netbeans']
  local roots = { canonical }
  local workspace_paths = activation.workspace_folder_paths(type(base) == 'table' and base.workspace_folders or nil)
  for _, path in ipairs(workspace_paths) do
    roots[#roots + 1] = activation.canonical(path)
  end
  local finished = false
  local function finish(started, err)
    if finished then
      return
    end
    finished = true
    if done then
      done(started, err)
    end
  end
  local function start_now()
    if allowed and not allowed() then
      finish(false, nil)
      return
    end
    if not netbeans_lsp_enabled() then
      finish(false, nil)
      return
    end
    if not activation.all_trusted(roots, cfg) then
      finish(false, nil)
      return
    end
    local major = M._gradle_jdk_needed_major(cfg, canonical)
    if not major then
      local started, err = M._start_project(canonical)
      finish(started, err)
      return
    end
    queue_gradle_jdk_install(cfg, major, function(ok)
      if not ok then
        finish(false, nil)
        return
      end
      if allowed and not allowed() then
        finish(false, nil)
        return
      end
      if not netbeans_lsp_enabled() then
        finish(false, nil)
        return
      end
      if not activation.all_trusted(roots, cfg) then
        finish(false, nil)
        return
      end
      local started, err = M._start_project(canonical)
      finish(started, err)
    end)
  end

  activation.ensure_trusted_roots(roots, cfg, function(trusted)
    if not trusted then
      finish(false, nil)
      return
    end
    start_now()
  end)
  if finished then
    return true
  end
  return 'pending'
end

--- Start the configured NetBeans LSP client for a project root without
--- opening or attaching a Java buffer. Later Java buffers reuse this client.
--- @param project_root string
--- @return boolean ok
--- @return string|nil err
--- @return integer|nil client_id
function M._start_project(project_root)
  local base = vim.lsp.config['netbeans']
  if type(base) ~= 'table' then
    return false, 'NetBeans LSP is not configured'
  end
  local normalized = activation.canonical(project_root)
  for _, client in ipairs(vim.lsp.get_clients({ name = 'netbeans' })) do
    local existing_root = client.config and client.config.root_dir
    if type(existing_root) == 'string' and activation.canonical(existing_root) == normalized then
      return true, nil, client.id
    end
  end
  local start_config = {}
  for key, value in pairs(base) do
    start_config[key] = value
  end
  start_config.name = 'netbeans'
  start_config.root_dir = normalized
  local ok, client_id = pcall(vim.lsp.start, start_config, { attach = false })
  if not ok then
    return false, 'could not start NetBeans LSP: ' .. tostring(client_id)
  end
  if client_id == nil then
    return false, 'NetBeans LSP did not start'
  end
  return true, nil, client_id
end

--- Re-apply setup options after a managed installation/update/rollback/repair
--- changed the selected launcher. Active LSP clients are left untouched;
--- future starts use the new selection.
--- @return table|nil
function M.refresh()
  if last_setup_opts then
    M.setup(vim.deepcopy(last_setup_opts))
  end
  return M.config
end

return M
