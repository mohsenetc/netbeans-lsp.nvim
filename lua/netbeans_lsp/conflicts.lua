--- Detect another Java language server attached to the same buffer as
--- NetBeans and warn once per buffer/server combination. Existing servers are
--- never stopped or reconfigured; the warning can be disabled with
--- `conflict_warning = false` in setup().

local M = {}

local warned = {}
local active_cfg ---@type table|nil
local enabled = true
local autocmd_group = 'NetBeansLspConflicts'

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


local function command_text(cmd)
  if type(cmd) == 'string' then
    return cmd
  end
  if type(cmd) ~= 'table' then
    return nil
  end
  local parts = {}
  for _, part in ipairs(cmd) do
    if type(part) == 'string' then
      parts[#parts + 1] = part
    end
  end
  return table.concat(parts, ' ')
end

--- Whether an LSP client looks like a non-NetBeans Java language server.
--- @param client table|nil
--- @return boolean
function M.is_other_java_language_server(client)
  if type(client) ~= 'table' or is_stopped(client) then
    return false
  end
  local name = tostring(client.name or ''):lower()
  if name == '' or name == 'netbeans' then
    return false
  end
  local patterns = {
    'jdtls',
    'eclipse.jdt.ls',
    'eclipse.jdt',
    'jdt.ls',
    'java-language-server',
    'java_language_server',
    'javalanguageserver',
    'java-lsp',
    'java_lsp',
  }
  for _, pattern in ipairs(patterns) do
    if name:find(pattern, 1, true) then
      return true
    end
  end
  local cfg = type(client.config) == 'table' and client.config or {}
  local cmd = command_text(cfg.cmd)
  if cmd then
    local lower = cmd:lower()
    for _, pattern in ipairs({
      'jdtls',
      'org.eclipse.jdt.ls',
      'java-language-server',
      'java_language_server',
      'javalanguageserver',
    }) do
      if lower:find(pattern, 1, true) then
        return true
      end
    end
  end
  if type(cfg.name) == 'string' and cfg.name ~= '' then
    local cfg_name = cfg.name:lower()
    if cfg_name ~= 'netbeans' and cfg_name:find('jdt', 1, true) then
      return true
    end
  end
  return false
end

local function is_java_buffer(bufnr)
  if type(bufnr) ~= 'number' or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if vim.bo[bufnr].filetype == 'java' then
    return true
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  return type(name) == 'string' and name:match('%.java$') ~= nil
end

--- Find non-NetBeans Java language server clients attached to a buffer.
--- @param bufnr integer|nil
--- @return table[] clients
function M.other_servers(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not is_java_buffer(bufnr) then
    return {}
  end
  local clients = vim.lsp.get_clients({ bufnr = bufnr }) or {}
  local out = {}
  for _, client in ipairs(clients) do
    if M.is_other_java_language_server(client) then
      out[#out + 1] = client
    end
  end
  return out
end

--- Return sorted unique names of conflicting Java language servers attached
--- alongside NetBeans on `bufnr`.
--- @param bufnr integer|nil
--- @return string[]
function M.conflict_names(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not is_java_buffer(bufnr) then
    return {}
  end
  local clients = vim.lsp.get_clients({ bufnr = bufnr }) or {}
  local has_netbeans = false
  local names = {}
  local seen = {}
  for _, client in ipairs(clients) do
    if type(client) == 'table' and not is_stopped(client) then
      if client.name == 'netbeans' then
        has_netbeans = true
      elseif M.is_other_java_language_server(client) then
        local name = tostring(client.name or '')
        if name == '' then
          name = 'other Java language server'
        end
        if not seen[name] then
          seen[name] = true
          names[#names + 1] = name
        end
      end
    end
  end
  if not has_netbeans then
    return {}
  end
  table.sort(names)
  return names
end

--- @param bufnr integer|nil
--- @return boolean
function M.has_conflict(bufnr)
  return #M.conflict_names(bufnr) > 0
end

local function should_warn(cfg)
  if cfg == nil then
    return enabled
  end
  return cfg.conflict_warning ~= false
end

local function notify_warning(bufnr, names)
  local name = vim.api.nvim_buf_get_name(bufnr)
  local target = name ~= '' and name or ('buffer ' .. tostring(bufnr))
  local servers = table.concat(names, ', ')
  vim.notify(
    ('NetBeans LSP: another Java language server (%s) is attached to %s; running two Java language servers can cause duplicate diagnostics, completion items, and conflicting edits. Disable one Java server or set conflict_warning = false to silence this warning.'):format(
      servers,
      target
    ),
    vim.log.levels.WARN
  )
end

--- Check a buffer for conflicting Java language servers and warn once for
--- each detected combination. Does not stop or modify any language server.
--- @param bufnr integer|nil
--- @param opts table|nil { cfg = table, silent = boolean, force = boolean }
--- @return string[] conflict_names
function M.check_buffer(bufnr, opts)
  opts = opts or {}
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local cfg = opts.cfg
  if cfg == nil and not enabled then
    return {}
  end
  if cfg == nil then
    cfg = active_cfg
  end
  if not should_warn(cfg) then
    return {}
  end
  local names = M.conflict_names(bufnr)
  if #names == 0 then
    warned[bufnr] = nil
    return {}
  end
  local marks = warned[bufnr] or {}
  warned[bufnr] = marks
  local current = {}
  for _, name in ipairs(names) do
    current[name] = true
  end
  -- Drop only conflicts that are actually resolved; a remaining server stays
  -- deduplicated even when another conflicting server joins or detaches.
  for name in pairs(marks) do
    if not current[name] then
      marks[name] = nil
    end
  end
  local has_new = false
  for _, name in ipairs(names) do
    if not marks[name] then
      has_new = true
      break
    end
  end
  if not opts.silent and has_new then
    for _, name in ipairs(names) do
      marks[name] = true
    end
    notify_warning(bufnr, names)
  end
  return names
end

local function schedule_check(bufnr, generation)
  vim.schedule(function()
    if generation ~= M._generation then
      return
    end
    M.check_buffer(bufnr)
  end)
end

M._generation = 0

--- Register conflict detection autocmds for the resolved configuration.
--- @param cfg table|nil resolved config; nil disables and clears autocmds
function M.setup(cfg)
  active_cfg = cfg
  enabled = cfg ~= nil and cfg.conflict_warning ~= false
  M._generation = M._generation + 1
  local generation = M._generation
  pcall(vim.api.nvim_del_augroup_by_name, autocmd_group)
  if not enabled then
    warned = {}
    return
  end
  local group = vim.api.nvim_create_augroup(autocmd_group, { clear = true })
  vim.api.nvim_create_autocmd('LspAttach', {
    group = group,
    desc = 'Warn when another Java language server shares a NetBeans buffer',
    callback = function(ev)
      schedule_check(ev.buf, generation)
    end,
  })
  vim.api.nvim_create_autocmd('LspDetach', {
    group = group,
    desc = 'Recheck conflicts after an LSP client detaches',
    callback = function(ev)
      -- Keep dedup state while the same conflict remains; check_buffer clears
      -- it only when the conflict is resolved.
      schedule_check(ev.buf, generation)
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    desc = 'Clear conflict warning state for removed buffers',
    callback = function(ev)
      warned[ev.buf] = nil
    end,
  })
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and is_java_buffer(bufnr) then
      schedule_check(bufnr, generation)
    end
  end
end

--- Remove conflict detection autocmds.
function M.teardown()
  M._generation = M._generation + 1
  pcall(vim.api.nvim_del_augroup_by_name, autocmd_group)
  warned = {}
  active_cfg = nil
  enabled = false
end

return M
