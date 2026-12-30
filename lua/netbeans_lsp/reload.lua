--- Build-file reload detection for running NetBeans projects.
---
--- Only build/configuration markers are watched: ordinary Java source edits are
--- handled by the language server itself, and projects without an initialized
--- active client need no prompt because the next launch's build fingerprint
--- picks up the change automatically. When a marker is saved for a running
--- project, offer a reload of that exact project root (or reload directly when
--- `reload.prompt = false`).

local M = {}

local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local root_mod = require('netbeans_lsp.root')

local autocmd_group = 'NetBeansLspReload'
local active_cfg ---@type table|nil
local enabled = false
local prompts_in_flight = {}
M._generation = 0

local CHOICES = {
  RELOAD = 'Reload project',
  SKIP = 'Not now',
}

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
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
    return activation.canonical(cfg.root_dir)
  end
  if type(client) == 'table' and type(client.root_dir) == 'string' and client.root_dir ~= '' then
    return activation.canonical(client.root_dir)
  end
  return nil
end

local function active_clients()
  local ok, clients = pcall(vim.lsp.get_clients, { name = 'netbeans' })
  if not ok or type(clients) ~= 'table' then
    return {}
  end
  local out = {}
  for _, client in ipairs(clients) do
    if type(client) == 'table' and not is_stopped(client) then
      out[#out + 1] = client
    end
  end
  return out
end

local function configured_root_policy()
  local ok, plugin = pcall(require, 'netbeans_lsp')
  if not ok or type(plugin) ~= 'table' or type(plugin.config) ~= 'table' then
    return nil
  end
  return plugin.config.root_policy
end

--- Whether an active client root is an explicit workspace/native root override
--- rather than the default build-marker resolver.
local function explicit_workspace_root(root)
  local policy = configured_root_policy()
  if type(policy) ~= 'table' then
    return false
  end
  if policy.mode == 'root_dir' then
    if type(policy.root_dir) == 'string' then
      return activation.canonical(vim.fn.expand(policy.root_dir)) == root
    elseif type(policy.root_dir) == 'function' then
      return true
    end
  elseif policy.mode == 'root_markers' then
    return true
  end
  return false
end

--- Whether `path` is actually owned by an active client rooted at `root`.
--- A nested independent Maven/Gradle build that resolves to a different build
--- root must not be treated as part of an ancestor client; reactor modules,
--- Gradle subprojects, and explicit workspace roots remain owned.
local function client_root_owns_path(root, path)
  if explicit_workspace_root(root) then
    return true
  end
  local root_info = root_mod.resolve(root)
  local root_is_build = type(root_info) == 'table'
    and type(root_info.root) == 'string'
    and root_info.root ~= ''
    and root_info.kind ~= nil
    and root_info.kind ~= 'git'
    and activation.canonical(root_info.root) == root
  if not root_is_build then
    -- A native/workspace root that is not itself a build root owns its contents.
    return true
  end
  local path_info = root_mod.resolve(path)
  if type(path_info) ~= 'table' or type(path_info.root) ~= 'string' or path_info.root == '' then
    return false
  end
  return activation.canonical(path_info.root) == root
end

--- Whether a path names one of the configured reload markers.
--- Basenames match markers such as `pom.xml`, `gradle-wrapper.properties`, and
--- `libs.versions.toml` anywhere under a project; path markers such as
--- `.mvn/maven.config` match path suffixes.
--- @param path string|nil
--- @param cfg table|nil
--- @return string|nil matched_marker
function M.marker_for(path, cfg)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local expanded = vim.fn.expand(path)
  local normalized = vim.fs.normalize(expanded):gsub('\\', '/')
  local base = vim.fs.basename(normalized)
  local markers = config.reload_markers(cfg or active_cfg)
  for _, marker in ipairs(markers) do
    if type(marker) == 'string' and marker ~= '' then
      local normalized_marker = marker:gsub('\\', '/')
      if
        base == normalized_marker
        or normalized == normalized_marker
        or normalized:sub(-(#normalized_marker + 1)) == '/' .. normalized_marker
      then
        return marker
      end
    end
  end
  return nil
end

--- Find the active project root whose client owns `path`. When active roots are
--- nested, the deepest matching root wins. Returns the canonical root and all
--- active clients using that root.
--- @param path string
--- @param opts table|nil { clients = table[] }
--- @return string|nil root
--- @return table[] clients
function M.find_project(path, opts)
  if type(path) ~= 'string' or path == '' then
    return nil, {}
  end
  opts = opts or {}
  local clients = opts.clients or active_clients()
  local lexical = root_mod.abspath(vim.fn.expand(path))
  local real = activation.canonical(path)
  local best_root
  local best_score
  local by_root = {}
  local ownership = {}
  for _, client in ipairs(clients) do
    if type(client) == 'table' and not is_stopped(client) then
      local raw_root = type(client.config) == 'table' and client.config.root_dir or client.root_dir
      if type(raw_root) == 'string' and raw_root ~= '' then
        local canonical_root = activation.canonical(raw_root)
        local lexical_root = root_mod.abspath(vim.fn.expand(raw_root))
        local matches = root_mod.is_ancestor(canonical_root, real)
          or root_mod.is_ancestor(canonical_root, lexical)
          or root_mod.is_ancestor(lexical_root, lexical)
          or root_mod.is_ancestor(lexical_root, real)
        if matches then
          if ownership[canonical_root] == nil then
            ownership[canonical_root] = client_root_owns_path(canonical_root, path)
          end
          if ownership[canonical_root] then
            by_root[canonical_root] = by_root[canonical_root] or {}
            by_root[canonical_root][#by_root[canonical_root] + 1] = client
            local score = math.max(#canonical_root, #lexical_root)
            if
              best_root == nil
              or score > best_score
              or (score == best_score and canonical_root < best_root)
            then
              best_root = canonical_root
              best_score = score
            end
          end
        end
      end
    end
  end
  if not best_root then
    return nil, {}
  end
  return best_root, by_root[best_root] or {}
end

local function project_still_active(root)
  for _, client in ipairs(active_clients()) do
    if client_root(client) == root then
      return true
    end
  end
  return false
end

local function add_workspace_roots(roots, seen, folders)
  if type(folders) ~= 'table' then
    return
  end
  for _, path in ipairs(activation.workspace_folder_paths(folders)) do
    if type(path) == 'string' and path ~= '' then
      local canonical = activation.canonical(path)
      if not seen[canonical] then
        seen[canonical] = true
        roots[#roots + 1] = canonical
      end
    end
  end
end

--- Same non-prompting launch trust scopes used by init.lua's project preflight:
--- the project root plus configured/active workspace folders.
local function launch_trust_roots(root)
  local roots = { root }
  local seen = { [root] = true }
  local ok_cfg, lsp_config = pcall(function()
    return vim.lsp.config and vim.lsp.config['netbeans']
  end)
  if ok_cfg and type(lsp_config) == 'table' then
    add_workspace_roots(roots, seen, lsp_config.workspace_folders)
  end
  for _, client in ipairs(active_clients()) do
    if client_root(client) == root then
      local cfg = type(client.config) == 'table' and client.config or {}
      add_workspace_roots(roots, seen, cfg.workspace_folders)
      add_workspace_roots(roots, seen, client.workspace_folders)
    end
  end
  return roots
end

local function reload_project(root, generation, path)
  if generation ~= M._generation or not enabled then
    return false
  end
  local cfg = active_cfg or {}
  local reload_cfg = type(cfg.reload) == 'table' and cfg.reload or {}
  if reload_cfg.enabled == false then
    return false
  end
  if type(path) == 'string' and path ~= '' and M.find_project(path) ~= root then
    return false
  end
  if not project_still_active(root) then
    return false
  end
  local trust_roots = launch_trust_roots(root)
  if not activation.all_trusted(trust_roots, cfg) then
    local denied
    for _, trust_root in ipairs(trust_roots) do
      if activation.get_decision(trust_root, cfg) ~= true then
        denied = trust_root
        break
      end
    end
    if denied and denied ~= root then
      notify(
        ('not reloading project %s: workspace folder is not trusted: %s. Run :NbTrust to allow reloading.'):format(
          root,
          denied
        ),
        vim.log.levels.WARN
      )
    else
      notify(
        ('not reloading project %s: project is not trusted. Run :NbTrust to allow reloading.'):format(root),
        vim.log.levels.WARN
      )
    end
    return false
  end
  local ok, result = pcall(function()
    local commands = require('netbeans_lsp.commands')
    return commands.reload(nil, { root = root })
  end)
  if not ok then
    notify(('could not reload project %s: %s'):format(root, tostring(result)), vim.log.levels.ERROR)
    return false
  end
  return result ~= false
end

local function offer_reload(root, marker, path, generation)
  if generation ~= M._generation or not enabled then
    return
  end
  local cfg = active_cfg or {}
  local reload_cfg = type(cfg.reload) == 'table' and cfg.reload or {}
  if reload_cfg.enabled == false then
    return
  end
  if reload_cfg.prompt == false then
    reload_project(root, generation, path)
    return
  end
  if #vim.api.nvim_list_uis() == 0 then
    notify(
      ('build file changed (%s): %s for project %s. Run :NbReload %s to reimport.'):format(
        marker,
        path,
        root,
        vim.fn.fnameescape(root)
      ),
      vim.log.levels.INFO
    )
    return
  end
  if prompts_in_flight[root] then
    return
  end
  prompts_in_flight[root] = generation
  local choices = { CHOICES.RELOAD, CHOICES.SKIP }
  local function finish(choice)
    if prompts_in_flight[root] == generation then
      prompts_in_flight[root] = nil
    end
    if generation ~= M._generation or not enabled then
      return
    end
    if choice == CHOICES.RELOAD or choice == 1 then
      reload_project(root, generation, path)
    end
  end
  local prompt = ('NetBeans LSP: build file changed (%s): %s\nReload project %s?'):format(
    marker,
    path,
    root
  )
  local ok, err = pcall(vim.ui.select, choices, { prompt = prompt }, finish)
  if not ok then
    prompts_in_flight[root] = nil
    notify('could not show reload prompt: ' .. tostring(err), vim.log.levels.WARN)
  end
end

--- Inspect a changed path and offer or perform a reload of its active project.
--- @param path string|nil
--- @return string|nil project_root
function M.on_file_change(path)
  if not enabled or path == nil or path == '' then
    return nil
  end
  local cfg = active_cfg or {}
  local reload_cfg = type(cfg.reload) == 'table' and cfg.reload or {}
  if reload_cfg.enabled == false then
    return nil
  end
  local marker = M.marker_for(path, cfg)
  if not marker then
    return nil
  end
  local root = M.find_project(path)
  if not root then
    return nil
  end
  offer_reload(root, marker, path, M._generation)
  return root
end

local function event_path(ev)
  if type(ev) == 'table' then
    if type(ev.file) == 'string' and ev.file ~= '' then
      return ev.file
    end
    if type(ev.buf) == 'number' and vim.api.nvim_buf_is_valid(ev.buf) then
      local name = vim.api.nvim_buf_get_name(ev.buf)
      if type(name) == 'string' and name ~= '' then
        return name
      end
    end
  end
  local ok, expanded = pcall(vim.fn.expand, '<afile>')
  if ok and type(expanded) == 'string' and expanded ~= '' then
    return expanded
  end
  return nil
end

--- Register build-file reload detection for the resolved configuration.
--- @param cfg table|nil resolved config; nil disables and clears autocmds
function M.setup(cfg)
  active_cfg = cfg
  local reload_cfg = type(cfg) == 'table' and type(cfg.reload) == 'table' and cfg.reload or {}
  enabled = cfg ~= nil and reload_cfg.enabled ~= false
  M._generation = M._generation + 1
  local generation = M._generation
  prompts_in_flight = {}
  pcall(vim.api.nvim_del_augroup_by_name, autocmd_group)
  if not enabled then
    return
  end
  local group = vim.api.nvim_create_augroup(autocmd_group, { clear = true })
  local function on_event(ev)
    local path = event_path(ev)
    if path == nil or generation ~= M._generation then
      return
    end
    M.on_file_change(path)
  end
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    desc = 'Offer NetBeans project reload after saving a build file',
    callback = on_event,
  })
  vim.api.nvim_create_autocmd('FileChangedShellPost', {
    group = group,
    desc = 'Offer NetBeans project reload after an external build-file change',
    callback = on_event,
  })
end

--- Remove all reload detection autocmds and pending prompts.
function M.teardown()
  M._generation = M._generation + 1
  pcall(vim.api.nvim_del_augroup_by_name, autocmd_group)
  prompts_in_flight = {}
  active_cfg = nil
  enabled = false
end

return M
