--- Project activation, bounded nested discovery, and project trust.
---
--- Automatic activation starts the NetBeans language server for a Java build
--- discovered from build markers before any Java buffer is opened. Trust
--- decisions are stored under Neovim's data directory, never in the project.

local M = {}

local uv = vim.uv or vim.loop

local state = require('netbeans_lsp.state')
local root_mod = require('netbeans_lsp.root')
local config = require('netbeans_lsp.config')

local activation_generation = 0
local activated = {}
local pending = {}
local pending_trust = {}
local active_root_policy = nil

local TRUST_ACCEPT = 'Trust project'
local TRUST_REJECT = 'Do not trust'
M.TRUST_ACCEPT = TRUST_ACCEPT
M.TRUST_REJECT = TRUST_REJECT

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
end

local function lsp_enabled()
  if type(vim.lsp.is_enabled) == 'function' then
    local ok, enabled = pcall(vim.lsp.is_enabled, 'netbeans')
    return not ok or enabled ~= false
  end
  return true
end

--- @param path string
--- @return string
function M.canonical(path)
  local normalized = root_mod.abspath(vim.fn.expand(path))
  local real = uv.fs_realpath(normalized) or normalized
  if #real > 1 and real:sub(-1) == '/' then
    real = real:sub(1, -2)
  end
  return real
end

-- Trust store ----------------------------------------------------------------

--- @return string
function M.trust_path()
  return vim.fs.joinpath(state.data_base(), 'trust.json')
end

--- @return table { projects = table<string, {trusted: boolean, decided_at: integer}> }
--- @return string|nil err
function M.load_trust()
  local data = { projects = {} }
  local fd = io.open(M.trust_path(), 'r')
  if not fd then
    return data, nil
  end
  local text = fd:read('*a')
  fd:close()
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok or type(decoded) ~= 'table' then
    return data, 'trust file is corrupt'
  end
  if type(decoded.projects) == 'table' then
    for path, entry in pairs(decoded.projects) do
      if type(path) == 'string' and type(entry) == 'table' and type(entry.trusted) == 'boolean' then
        data.projects[path] = {
          trusted = entry.trusted,
          decided_at = type(entry.decided_at) == 'number' and entry.decided_at or nil,
        }
      end
    end
  end
  return data, nil
end

--- @param data table
--- @return boolean|nil ok
--- @return string|nil err
function M.save_trust(data)
  local paths = state.ensure_data_dirs()
  local path = M.trust_path()
  local tmp = path .. '.tmp-' .. tostring(uv.os_getpid()) .. '-' .. tostring(uv.hrtime())
  local encoded = vim.json.encode({
    version = 1,
    projects = data.projects or {},
  }) .. '\n'
  local fd, open_err = uv.fs_open(tmp, 'w', 384)
  if not fd then
    return nil, 'could not open trust file: ' .. tostring(open_err)
  end
  local function cleanup()
    pcall(uv.fs_close, fd)
    pcall(os.remove, tmp)
  end
  local offset = 0
  while offset < #encoded do
    local written, write_err = uv.fs_write(fd, encoded:sub(offset + 1), offset)
    if not written or written <= 0 then
      cleanup()
      return nil, 'could not write trust file: ' .. tostring(write_err or 'short write')
    end
    offset = offset + written
  end
  local synced, sync_err = uv.fs_fsync(fd)
  if not synced then
    cleanup()
    return nil, 'could not sync trust file: ' .. tostring(sync_err)
  end
  local closed, close_err = uv.fs_close(fd)
  if not closed then
    pcall(os.remove, tmp)
    return nil, 'could not close trust file: ' .. tostring(close_err)
  end
  local moved, rename_err = uv.fs_rename(tmp, path)
  if not moved then
    pcall(os.remove, tmp)
    return nil, 'could not replace trust file: ' .. tostring(rename_err)
  end
  return true
end

--- Return stored decision: true, false, or nil when never decided.
--- @param root string
--- @param cfg table|nil
--- @return boolean|nil
function M.get_decision(root, cfg)
  if type(cfg) == 'table' and type(cfg.activation) == 'table' and cfg.activation.trust == false then
    return true
  end
  local canonical = M.canonical(root)
  local data = M.load_trust()
  local entry = data.projects[canonical]
  if entry and type(entry.trusted) == 'boolean' then
    return entry.trusted
  end
  return nil
end

--- @param root string
--- @param trusted boolean
--- @return boolean|nil ok
--- @return string|nil err
function M.set_trust(root, trusted)
  local canonical = M.canonical(root)
  local ok_inst, installer = pcall(require, 'netbeans_lsp.installer')
  if not ok_inst or type(installer.with_lock) ~= 'function' then
    return nil, 'trust lock unavailable'
  end
  local saved, save_err = installer.with_lock('trust', { wait_timeout = 30000 }, function()
    local data = M.load_trust()
    data.projects[canonical] = {
      trusted = trusted == true,
      decided_at = os.time(),
    }
    local ok, err = M.save_trust(data)
    if not ok then
      return nil, err
    end
    return true
  end)
  if not saved then
    return nil, save_err
  end
  return true
end

--- @param root string
--- @param cfg table|nil
--- @return boolean
function M.is_trusted(root, cfg)
  return M.get_decision(root, cfg) == true
end

--- Validate trust for a set of project/workspace roots in order, deduplicated
--- and canonicalized. Stops at the first untrusted/denied root.
--- @param roots string[]
--- @param cfg table|nil
--- @param callback fun(trusted: boolean)
function M.ensure_trusted_roots(roots, cfg, callback)
  local list = {}
  local seen = {}
  for _, path in ipairs(roots or {}) do
    if type(path) == 'string' and path ~= '' then
      local canonical = M.canonical(path)
      if not seen[canonical] then
        seen[canonical] = true
        list[#list + 1] = canonical
      end
    end
  end
  local index = 0
  local function next_root()
    index = index + 1
    if index > #list then
      callback(true)
      return
    end
    M.ensure_trusted(list[index], cfg, function(trusted)
      if not trusted then
        callback(false)
        return
      end
      next_root()
    end)
  end
  next_root()
end

--- @param roots string[]
--- @param cfg table|nil
--- @return boolean
function M.all_trusted(roots, cfg)
  for _, path in ipairs(roots or {}) do
    if type(path) == 'string' and path ~= '' and M.get_decision(path, cfg) ~= true then
      return false
    end
  end
  return true
end

--- Convert an LSP workspace_folders list into canonical filesystem paths.
--- @param folders table|nil
--- @return string[]
function M.workspace_folder_paths(folders)
  local out = {}
  if type(folders) ~= 'table' then
    return out
  end
  for _, folder in ipairs(folders) do
    local uri = type(folder) == 'table' and folder.uri or (type(folder) == 'string' and folder or nil)
    if type(uri) == 'string' and uri ~= '' then
      local path
      if uri:match('^file:') then
        local ok, fname = pcall(vim.uri_to_fname, uri)
        if ok then
          path = fname
        end
      else
        path = uri
      end
      if type(path) == 'string' and path ~= '' then
        out[#out + 1] = path
      end
    end
  end
  return out
end

--- Workspace folders from the currently resolved/merged NetBeans LSP config.
--- @return string[]
function M.current_workspace_paths()
  local lsp_cfg = vim.lsp.config['netbeans']
  local folders = type(lsp_cfg) == 'table' and lsp_cfg.workspace_folders or nil
  return M.workspace_folder_paths(folders)
end

--- Resolve the effective project root for the no-argument current-root trust
--- selection, honoring the active root policy where it can be resolved without
--- a Java buffer.
--- @param path string
--- @return string|nil
function M.resolve_trust_root(path)
  local normalized = M.canonical(path)
  local policy = active_root_policy
  if policy then
    if policy.mode == 'root_dir' and type(policy.root_dir) == 'string' then
      return M.canonical(vim.fn.expand(policy.root_dir))
    elseif policy.mode == 'root_markers' and type(policy.root_markers) == 'table' then
      local probe = vim.fs.joinpath(normalized, '__netbeans_lsp_probe__')
      local found = vim.fs.root(probe, policy.root_markers)
      if type(found) == 'string' and found ~= '' then
        return M.canonical(found)
      end
    end
  end
  local resolved = root_mod.resolve(normalized).root
  if type(resolved) == 'string' and resolved ~= '' then
    return M.canonical(resolved)
  end
  return normalized
end

--- Resolve the trust key for an explicit path argument. Named workspace
--- folders win over the configured primary root policy; an independent path
--- resolves via the default project/aggregator lookup instead of being mapped
--- onto an unrelated fixed root_dir override.
--- @param path string
--- @return string
function M.resolve_explicit_trust_root(path)
  local canonical = M.canonical(path)
  local deepest_workspace
  local deepest_length = -1
  for _, workspace in ipairs(M.current_workspace_paths()) do
    local workspace_canonical = M.canonical(workspace)
    if canonical == workspace_canonical then
      return workspace_canonical
    end
    if
      root_mod.is_ancestor(workspace_canonical, canonical)
      and #workspace_canonical > deepest_length
    then
      deepest_workspace = workspace_canonical
      deepest_length = #workspace_canonical
    end
  end
  if deepest_workspace then
    return deepest_workspace
  end
  local policy = active_root_policy
  if policy and policy.mode == 'root_dir' and type(policy.root_dir) == 'string' then
    local configured = M.canonical(vim.fn.expand(policy.root_dir))
    if canonical == configured or root_mod.is_ancestor(configured, canonical) then
      return configured
    end
  end
  local resolved = root_mod.resolve(canonical).root
  if type(resolved) == 'string' and resolved ~= '' then
    return M.canonical(resolved)
  end
  return canonical
end

--- Request trust if no decision exists. Calls `callback(true|false)`.
--- In headless sessions without a UI the project is not trusted automatically.
--- @param root string
--- @param cfg table|nil
--- @param callback fun(trusted: boolean)
function M.ensure_trusted(root, cfg, callback)
  local canonical = M.canonical(root)
  local decision = M.get_decision(canonical, cfg)
  if decision == true then
    callback(true)
    return
  end
  if decision == false then
    notify('project is not trusted: ' .. canonical .. '. Run :NbTrust to allow importing it.', vim.log.levels.WARN)
    callback(false)
    return
  end
  if #vim.api.nvim_list_uis() == 0 then
    notify(
      'project is not trusted (no UI available for prompt): ' .. canonical .. '. Run :NbTrust to allow importing it.',
      vim.log.levels.WARN
    )
    callback(false)
    return
  end
  local waiters = pending_trust[canonical]
  if waiters then
    waiters[#waiters + 1] = callback
    return
  end
  waiters = { callback }
  pending_trust[canonical] = waiters
  vim.ui.select({ TRUST_ACCEPT, TRUST_REJECT }, {
    prompt = 'NetBeans LSP: trust project ' .. canonical .. '? Importing may execute build logic.',
  }, function(choice)
    local callbacks = pending_trust[canonical] or {}
    pending_trust[canonical] = nil
    local trusted = choice == TRUST_ACCEPT
    if choice == TRUST_ACCEPT or choice == TRUST_REJECT then
      local ok, err = M.set_trust(canonical, trusted)
      if not ok then
        notify('could not save trust decision: ' .. tostring(err), vim.log.levels.WARN)
      end
    end
    for _, cb in ipairs(callbacks) do
      vim.schedule(function()
        cb(trusted)
      end)
    end
  end)
end

-- Discovery ------------------------------------------------------------------

local IGNORED_DIRS = {
  ['node_modules'] = true,
  ['target'] = true,
  ['build'] = true,
  ['out'] = true,
  ['dist'] = true,
  ['.git'] = true,
  ['.gradle'] = true,
  ['.idea'] = true,
}

local function marker_present(dir, markers)
  local found = {}
  for _, name in ipairs(markers) do
    if uv.fs_stat(vim.fs.joinpath(dir, name)) then
      found[#found + 1] = name
    end
  end
  return found
end

local function kind_for(markers_present)
  for _, name in ipairs(markers_present) do
    if name == 'pom.xml' then
      return 'maven'
    end
    if name == 'build.gradle' or name == 'build.gradle.kts' or name == 'settings.gradle' or name == 'settings.gradle.kts' then
      return 'gradle'
    end
  end
  return 'project'
end

--- Discover Java build roots at `start_dir` and (bounded) below it.
--- @param start_dir string|nil
--- @param cfg table|nil resolved setup config
--- @return table[] candidates { root, kind, markers }
function M.discover(start_dir, cfg)
  cfg = cfg or {}
  local activation = type(cfg.activation) == 'table' and cfg.activation or {}
  if activation.enabled == false then
    return {}
  end
  local markers = config.activation_markers(cfg)
  if #markers == 0 then
    return {}
  end
  local base = M.canonical(start_dir or vim.uv.cwd())
  local st = uv.fs_stat(base)
  local candidates = {}
  local seen = {}

  local function effective_root(dir)
    local policy = active_root_policy
    if policy then
      if policy.mode == 'root_dir' then
        if type(policy.root_dir) == 'string' then
          return M.canonical(vim.fn.expand(policy.root_dir))
        elseif type(policy.root_dir) == 'function' then
          -- A dynamic resolver requires a Java buffer; defer background start.
          return nil
        end
      elseif policy.mode == 'root_markers' and type(policy.root_markers) == 'table' then
        local probe = vim.fs.joinpath(dir, '__netbeans_lsp_probe__')
        local found = vim.fs.root(probe, policy.root_markers)
        if type(found) == 'string' and found ~= '' then
          return M.canonical(found)
        end
        return nil
      end
    end
    local resolved = root_mod.resolve(dir).root
    if type(resolved) == 'string' and resolved ~= '' then
      return M.canonical(resolved)
    end
    return M.canonical(dir)
  end

  local function add_candidate(dir, found)
    local canonical = effective_root(dir)
    if canonical and not seen[canonical] then
      seen[canonical] = true
      candidates[#candidates + 1] = {
        root = canonical,
        kind = kind_for(found),
        markers = found,
      }
    end
  end

  local base_found = marker_present(base, markers)
  if #base_found > 0 then
    add_candidate(base, base_found)
    return candidates
  end
  if activation.nested == false then
    return candidates
  end
  local depth_limit = tonumber(activation.nested_depth or 1) or 1
  if depth_limit < 1 then
    return candidates
  end
  depth_limit = math.min(depth_limit, 3)

  local function scan_children(dir, depth)
    if depth > depth_limit then
      return
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return
    end
    local names = {}
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if not IGNORED_DIRS[name] and not name:match('^%.') then
        local path = vim.fs.joinpath(dir, name)
        local child_stat = uv.fs_stat(path)
        if (kind == 'directory' or (child_stat and child_stat.type == 'directory')) then
          names[#names + 1] = path
        end
      end
    end
    table.sort(names)
    for _, child in ipairs(names) do
      local found = marker_present(child, markers)
      if #found > 0 then
        add_candidate(child, found)
      elseif depth < depth_limit then
        scan_children(child, depth + 1)
      end
    end
  end
  scan_children(base, 1)
  table.sort(candidates, function(a, b)
    return a.root < b.root
  end)
  return candidates
end

-- Activation -----------------------------------------------------------------

local function existing_client_for_root(canonical_root)
  local ok, clients = pcall(vim.lsp.get_clients, { name = 'netbeans' })
  if not ok or type(clients) ~= 'table' then
    return false
  end
  for _, client in ipairs(clients) do
    local root_dir = client.config and client.config.root_dir
    if type(root_dir) == 'string' and M.canonical(root_dir) == canonical_root then
      return true
    end
  end
  return false
end

--- @param target table
--- @param base string
--- @return string
function M.format_candidate(target, base)
  local rel = target.root
  if base and rel:sub(1, #base + 1) == base .. '/' then
    rel = rel:sub(#base + 2)
  end
  if rel == '' then
    rel = '.'
  end
  return ('%s (%s)'):format(rel, tostring(target.kind or 'project'))
end

--- Activate a project discovered from `start_dir`.
--- @param start_dir string|nil
--- @param cfg table|nil
--- @param opts table|nil { start_project = fn, ui_available = boolean }
--- @return boolean started_or_queued
function M.activate(start_dir, cfg, opts)
  opts = opts or {}
  cfg = cfg or {}
  local generation = activation_generation
  local activation = type(cfg.activation) == 'table' and cfg.activation or {}
  if activation.enabled == false then
    return false
  end
  local base = M.canonical(start_dir or vim.uv.cwd())
  local candidates = M.discover(base, cfg)
  if #candidates == 0 then
    return false
  end

  local function proceed(candidate)
    if generation ~= activation_generation or not candidate then
      return false
    end
    local canonical_root = M.canonical(candidate.root)
    if activated[canonical_root] or pending[canonical_root] then
      return false
    end
    if existing_client_for_root(canonical_root) then
      activated[canonical_root] = true
      return false
    end
    pending[canonical_root] = true
    local function still_allowed()
      if generation ~= activation_generation then
        return false
      end
      if not lsp_enabled() then
        return false
      end
      if M.get_decision(canonical_root, cfg) ~= true then
        return false
      end
      return true
    end
    local function finish(trusted)
      if not trusted then
        pending[canonical_root] = nil
        return
      end
      if not still_allowed() then
        pending[canonical_root] = nil
        return
      end
      if activated[canonical_root] then
        pending[canonical_root] = nil
        return
      end
      local start_fn = opts.start_project or M._start_project
      if type(start_fn) ~= 'function' then
        pending[canonical_root] = nil
        notify('project activation is not configured', vim.log.levels.WARN)
        return
      end
      local settled = false
      local function complete(started, err)
        if settled then
          return
        end
        settled = true
        pending[canonical_root] = nil
        if not started then
          if err then
            notify(
              'could not start project ' .. canonical_root .. ': ' .. tostring(err),
              vim.log.levels.WARN
            )
          end
          return
        end
        if not still_allowed() then
          return
        end
        if activated[canonical_root] then
          return
        end
        activated[canonical_root] = true
        if opts.on_activated then
          opts.on_activated(canonical_root, candidate)
        end
      end
      local ok, started, err = pcall(
        start_fn,
        canonical_root,
        candidate.root,
        cfg,
        complete,
        still_allowed
      )
      if not ok then
        complete(false, started)
        return
      end
      if started == 'pending' then
        return
      end
      if started then
        complete(true)
      else
        complete(false, err)
      end
    end
    local ok, err = pcall(M.ensure_trusted, canonical_root, cfg, finish)
    if not ok then
      pending[canonical_root] = nil
      notify('trust check failed for ' .. canonical_root .. ': ' .. tostring(err), vim.log.levels.WARN)
      return false
    end
    return true
  end

  if #candidates == 1 then
    return proceed(candidates[1])
  end

  local ui_available = opts.ui_available
  if ui_available == nil then
    ui_available = #vim.api.nvim_list_uis() > 0
  end
  if not ui_available then
    local labels = {}
    for _, candidate in ipairs(candidates) do
      labels[#labels + 1] = M.format_candidate(candidate, base)
    end
    notify(
      'multiple Java builds found: ' .. table.concat(labels, ', ') .. '. Open a specific project or configure activation.markers.',
      vim.log.levels.INFO
    )
    return false
  end
  vim.ui.select(candidates, {
    prompt = 'NetBeans LSP: choose a Java project to activate',
    format_item = function(candidate)
      return M.format_candidate(candidate, base)
    end,
  }, function(choice)
    if choice then
      proceed(choice)
    end
  end)
  return true
end

--- Reset in-memory activation state (used by setup and tests).
function M.reset()
  activated = {}
  pending = {}
end

--- Configure automatic activation and register startup autocmds.
--- @param cfg table resolved setup config
--- @param start_project function
--- @param root_policy table|nil effective root selection policy from setup
function M.setup(cfg, start_project, root_policy)
  activation_generation = activation_generation + 1
  local generation = activation_generation
  M._config = cfg
  M._start_project = start_project
  active_root_policy = root_policy
  activated = {}
  pending = {}
  local group = vim.api.nvim_create_augroup('NetBeansLspActivation', { clear = true })
  local activation = type(cfg.activation) == 'table' and cfg.activation or {}
  if activation.enabled == false then
    return
  end
  local function trigger()
    if generation ~= activation_generation then
      return
    end
    M.activate(vim.uv.cwd(), cfg)
  end
  vim.api.nvim_create_autocmd('VimEnter', {
    group = group,
    callback = function()
      if generation ~= activation_generation then
        return
      end
      vim.schedule(trigger)
    end,
  })
  if vim.v.vim_did_enter == 1 then
    vim.schedule(trigger)
  end
end

--- Remove activation autocmds.
function M.teardown()
  activation_generation = activation_generation + 1
  pcall(vim.api.nvim_del_augroup_by_name, 'NetBeansLspActivation')
  pending = {}
  active_root_policy = nil
end

return M
