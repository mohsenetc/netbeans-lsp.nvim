--- Plugin-owned paths and live session records.
---
--- Each launched server gets its own NetBeans user directory under Neovim's
--- cache directory, so concurrent or retried launches never share lock files
--- or logs. The directory name includes the project root, Neovim's PID, and a
--- per-process launch counter; the record is bound to the LSP config table in
--- `cmd` and consumed by the matching client in `on_init`.

local legacy = require('netbeans_lsp.legacy')

local M = {}

--- @type table<integer, table>
local sessions_by_client = {}
local launch_seq = 0

local function base_dir()
  local dir = vim.fs.joinpath(vim.fn.stdpath('cache'), legacy.CACHE_DIR_NAME)
  vim.fn.mkdir(dir, 'p')
  return dir
end

--- Root directory for plugin state.
--- @return string
function M.base()
  return base_dir()
end

--- Root directory for durable, plugin-managed data (downloads, installs,
--- manifest). Honours `stdpath("data")` / XDG_DATA_HOME.
--- @return string
function M.data_base()
  legacy.migrate_data()
  return vim.fs.joinpath(vim.fn.stdpath('data'), legacy.DATA_DIR_NAME)
end

--- Proposed durable directory layout:
---   <data>/netbeans/<version>/
---   <data>/jdks/<major>/
---   <data>/maven/<version>/
---   <data>/downloads/
---   <data>/locks/
---   <data>/manifest.json
--- @return table
function M.data_paths()
  local root = M.data_base()
  return {
    root = root,
    netbeans = vim.fs.joinpath(root, 'netbeans'),
    jdks = vim.fs.joinpath(root, 'jdks'),
    maven = vim.fs.joinpath(root, 'maven'),
    downloads = vim.fs.joinpath(root, 'downloads'),
    locks = vim.fs.joinpath(root, 'locks'),
    manifest = vim.fs.joinpath(root, 'manifest.json'),
  }
end

--- Create the durable data directories if needed.
--- @return table paths
function M.ensure_data_dirs()
  local paths = M.data_paths()
  for _, dir in ipairs({ paths.root, paths.netbeans, paths.jdks, paths.maven, paths.downloads, paths.locks }) do
    vim.fn.mkdir(dir, 'p')
  end
  return paths
end

--- @param root string|nil
--- @return string
local function root_tag(root)
  if not root or root == '' then
    return 'no-root'
  end
  root = vim.fs.normalize(root)
  if #root > 1 and root:sub(-1) == '/' then
    root = root:sub(1, -2)
  end
  local name = vim.fs.basename(root):gsub('[^%w._-]', '_')
  if #name > 32 then
    name = name:sub(1, 32)
  end
  local hash = vim.fn.sha256(root):sub(1, 12)
  return name .. '-' .. hash
end

--- Stable sanitized directory tag for a project root.
--- @param root string|nil
--- @return string
function M.root_tag(root)
  return root_tag(root)
end

--- Paths for one unique session rooted at `root`.
--- @param root string|nil
--- @return table
function M.session_paths(root)
  launch_seq = launch_seq + 1
  local sequence = launch_seq
  local dir = vim.fs.joinpath(
    base_dir(),
    'sessions',
    ('%s-%d-%d'):format(root_tag(root), vim.uv.os_getpid(), sequence)
  )
  local userdir = vim.fs.joinpath(dir, 'userdir')
  local logs = vim.fs.joinpath(dir, 'logs')
  vim.fn.mkdir(userdir, 'p')
  vim.fn.mkdir(logs, 'p')
  return {
    dir = dir,
    root = root,
    launch_seq = sequence,
    userdir = userdir,
    logs_dir = logs,
    pid_file = vim.fs.joinpath(dir, 'server.pid'),
    stderr_log = vim.fs.joinpath(logs, 'server-stderr.log'),
    output_log = vim.fs.joinpath(logs, 'server-output.log'),
    messages_log = vim.fs.joinpath(userdir, 'var', 'log', 'messages.log'),
  }
end

--- Record a launch before the client has an id and bind it to the resolved
--- LSP config table passed to `cmd`. Neovim passes the same config table to the
--- client created for that launch, so retries or concurrent launches cannot
--- consume each other's record.
--- @param root string|nil
--- @param config table|nil LSP client config table (mutated with the binding)
--- @return table
function M.new_launch(root, config)
  local session = M.session_paths(root)
  session.created_at = vim.uv.now()
  if type(config) == 'table' then
    config._netbeans_lsp_session = session
  end
  return session
end

--- Bind the session created for a launch to the initialized client.
--- @param client vim.lsp.Client
--- @return table
function M.attach_client(client)
  local config = client.config or {}
  local session = config._netbeans_lsp_session
  if session then
    config._netbeans_lsp_session = nil
  else
    session = M.session_paths(config.root_dir or config.cmd_cwd)
  end
  session.client_id = client.id
  sessions_by_client[client.id] = session
  return session
end

--- @param client_or_id vim.lsp.Client|integer
--- @return table|nil
function M.for_client(client_or_id)
  local id = type(client_or_id) == 'table' and client_or_id.id or client_or_id
  if not id then
    return nil
  end
  return sessions_by_client[id]
end

--- Return the launch session bound to a client id even before on_init has
--- consumed it into sessions_by_client (for notifications arriving before the
--- initialize response).
--- @param client_id integer|nil
--- @return table|nil
function M.pending_session(client_id)
  if type(client_id) ~= 'number' then
    return nil
  end
  local ok, client = pcall(vim.lsp.get_client_by_id, client_id)
  local cfg = ok and client and client.config
  if type(cfg) == 'table' and type(cfg._netbeans_lsp_session) == 'table' then
    return cfg._netbeans_lsp_session
  end
  return nil
end

--- @param client_id integer
function M.detach_client(client_id)
  local session = sessions_by_client[client_id]
  if session and type(session.release_index) == 'function' then
    pcall(session.release_index)
    session.release_index = nil
  end
  sessions_by_client[client_id] = nil
end

--- Session directory name prefixes for a project root, including normalized
--- and symlink-resolved variants so explicit native roots match their sessions.
--- @param root string|nil
--- @return table<string, boolean>|nil
local function root_prefixes(root)
  if type(root) ~= 'string' or root == '' then
    return nil
  end
  local prefixes = {}
  local function add(path)
    if type(path) == 'string' and path ~= '' then
      prefixes[root_tag(path) .. '-'] = true
    end
  end
  local expanded = vim.fn.expand(root)
  add(expanded)
  local normalized = vim.fs.normalize(expanded)
  add(normalized)
  local real = vim.uv.fs_realpath(normalized)
  if real then
    add(real)
  end
  return prefixes
end

--- Newest session directories, newest first.
--- @param limit integer|nil
--- @param root string|nil when given, only sessions created for that root
--- @return string[]
function M.recent_sessions(limit, root)
  limit = limit or 5
  local sessions_dir = vim.fs.joinpath(base_dir(), 'sessions')
  local handle = vim.uv.fs_scandir(sessions_dir)
  if not handle then
    return {}
  end
  local prefixes = root_prefixes(root)
  local entries = {}
  while true do
    local name, kind = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == 'directory' then
      local matches = prefixes == nil
      if not matches then
        for prefix in pairs(prefixes) do
          if name:sub(1, #prefix) == prefix then
            matches = true
            break
          end
        end
      end
      if matches then
        local path = vim.fs.joinpath(sessions_dir, name)
        local st = vim.uv.fs_stat(path)
        local mtime = st and st.mtime or {}
        local pid_text, sequence_text = name:match('%-([%d]+)%-([%d]+)$')
        entries[#entries + 1] = {
          path = path,
          name = name,
          mtime_sec = tonumber(mtime.sec) or 0,
          mtime_nsec = tonumber(mtime.nsec) or 0,
          pid = tonumber(pid_text),
          sequence = tonumber(sequence_text),
        }
      end
    end
  end
  -- Single descending sort tuple: full mtime, PID grouping, numeric launch
  -- sequence, then name. Keeping one comparator order avoids non-transitive
  -- cycles when equal-time sessions mix PIDs and sequence numbers.
  table.sort(entries, function(a, b)
    if a.mtime_sec ~= b.mtime_sec then
      return a.mtime_sec > b.mtime_sec
    end
    if a.mtime_nsec ~= b.mtime_nsec then
      return a.mtime_nsec > b.mtime_nsec
    end
    local a_pid = a.pid or -1
    local b_pid = b.pid or -1
    if a_pid ~= b_pid then
      return a_pid > b_pid
    end
    local a_sequence = a.sequence or -1
    local b_sequence = b.sequence or -1
    if a_sequence ~= b_sequence then
      return a_sequence > b_sequence
    end
    return a.name > b.name
  end)
  local out = {}
  for index = 1, math.min(limit, #entries) do
    out[index] = entries[index].path
  end
  return out
end

--- Rebuild paths for an existing session directory.
--- @param dir string
--- @return table
function M.paths_from_dir(dir)
  local userdir = vim.fs.joinpath(dir, 'userdir')
  local logs = vim.fs.joinpath(dir, 'logs')
  return {
    dir = dir,
    userdir = userdir,
    logs_dir = logs,
    pid_file = vim.fs.joinpath(dir, 'server.pid'),
    stderr_log = vim.fs.joinpath(logs, 'server-stderr.log'),
    output_log = vim.fs.joinpath(logs, 'server-output.log'),
    messages_log = vim.fs.joinpath(userdir, 'var', 'log', 'messages.log'),
  }
end

return M
