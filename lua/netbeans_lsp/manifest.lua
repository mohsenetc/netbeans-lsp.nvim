--- Read/write the plugin's durable installation manifest.

local M = {}

local state = require('netbeans_lsp.state')

local MANIFEST_VERSION = 1

--- @return table
function M.empty()
  return {
    version = MANIFEST_VERSION,
    netbeans = { installed = {} },
    jdks = {},
    maven = {},
  }
end

--- A version selector must be a single safe path component: it is used in
--- directory names, archive names, and URLs.
--- @param version any
--- @return boolean
function M.valid_version(version)
  if type(version) ~= 'string' or #version == 0 or #version > 64 then
    return false
  end
  if version:match('^[%w][%w_.-]*$') == nil then
    return false
  end
  return version:find('..', 1, true) == nil
end

--- @param data table
local function normalize(data)
  if type(data) ~= 'table' or vim.islist(data) then
    return M.empty()
  end
  data.version = type(data.version) == 'number' and data.version or MANIFEST_VERSION
  if type(data.netbeans) ~= 'table' or vim.islist(data.netbeans) then
    data.netbeans = { installed = {} }
  end
  local raw_installed = data.netbeans.installed
  local installed = {}
  if type(raw_installed) == 'table' and not vim.islist(raw_installed) then
    for version, entry in pairs(raw_installed) do
      if M.valid_version(version) and type(entry) == 'table' and not vim.islist(entry) then
        if type(entry.launcher) == 'string' and entry.launcher ~= '' then
          installed[version] = {
            version = version,
            path = type(entry.path) == 'string' and entry.path or nil,
            launcher = entry.launcher,
            bundle_root = type(entry.bundle_root) == 'string' and entry.bundle_root or nil,
            checksum = type(entry.checksum) == 'string' and entry.checksum or nil,
            installed_at = type(entry.installed_at) == 'number' and entry.installed_at or nil,
          }
        end
      end
    end
  end
  data.netbeans.installed = installed
  local current = data.netbeans.current
  if type(current) ~= 'string' or M.valid_version(current) == false or not installed[current] then
    data.netbeans.current = nil
  end
  local previous = data.netbeans.previous
  if type(previous) ~= 'string' or M.valid_version(previous) == false or not installed[previous] then
    data.netbeans.previous = nil
  end
  local raw_jdks = data.jdks
  local jdks = {}
  if type(raw_jdks) == 'table' and not vim.islist(raw_jdks) then
    for major, entry in pairs(raw_jdks) do
      local major_num = type(major) == 'string' and tonumber(major) or major
      if
        type(major_num) == 'number'
        and major_num >= 8
        and major_num <= 99
        and math.floor(major_num) == major_num
        and type(entry) == 'table'
        and not vim.islist(entry)
        and type(entry.home) == 'string'
        and entry.home ~= ''
      then
        jdks[tostring(major_num)] = {
          major = major_num,
          home = entry.home,
          path = type(entry.path) == 'string' and entry.path or nil,
          version = type(entry.version) == 'string' and entry.version or nil,
          vendor = type(entry.vendor) == 'string' and entry.vendor or nil,
          checksum = type(entry.checksum) == 'string' and entry.checksum or nil,
          installed_at = type(entry.installed_at) == 'number' and entry.installed_at or nil,
        }
      end
    end
  end
  data.jdks = jdks
  local raw_maven = data.maven
  local maven = {}
  if type(raw_maven) == 'table' and not vim.islist(raw_maven) then
    local installed = {}
    if type(raw_maven.installed) == 'table' and not vim.islist(raw_maven.installed) then
      for version, entry in pairs(raw_maven.installed) do
        if
          M.valid_version(version)
          and type(entry) == 'table'
          and not vim.islist(entry)
          and type(entry.executable) == 'string'
          and entry.executable ~= ''
        then
          installed[version] = {
            version = version,
            path = type(entry.path) == 'string' and entry.path or nil,
            executable = entry.executable,
            checksum = type(entry.checksum) == 'string' and entry.checksum or nil,
            installed_at = type(entry.installed_at) == 'number' and entry.installed_at or nil,
          }
        end
      end
    end
    if next(installed) ~= nil then
      maven.installed = installed
    end
    local current = raw_maven.current
    if type(current) == 'string' and M.valid_version(current) and installed[current] then
      maven.current = current
    end
  end
  data.maven = maven
  return data
end

--- @return string
function M.path()
  return state.data_paths().manifest
end

--- Load the manifest. A missing manifest is normal; a corrupt one is
--- reported so the caller can recover/rebuild.
--- @return table data
--- @return string|nil err
function M.load()
  local path = M.path()
  local fd = io.open(path, 'r')
  if not fd then
    return M.empty(), nil
  end
  local text = fd:read('*a')
  fd:close()
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok or type(decoded) ~= 'table' then
    return M.empty(), 'manifest is corrupt: ' .. path
  end
  return normalize(decoded), nil
end

--- Save the manifest atomically. Writes go to a temporary file that is only
--- renamed over the manifest after write/fsync/close all succeed; on any error
--- the old manifest and all existing installations are left untouched.
--- @param data table
--- @return boolean|nil ok
--- @return string|nil err
function M.save(data)
  local fs = M._fs or vim.uv
  local paths = state.ensure_data_dirs()
  local path = paths.manifest
  local tmp = path .. '.tmp-' .. tostring(fs.os_getpid and fs.os_getpid() or vim.uv.os_getpid())
  local encoded = vim.json.encode(normalize(data)) .. '\n'
  local fd, open_err = fs.fs_open(tmp, 'w', 384)
  if not fd then
    return nil, 'could not open manifest temp file: ' .. tostring(open_err)
  end
  local function cleanup()
    pcall(fs.fs_close, fd)
    pcall(os.remove, tmp)
  end
  local offset = 0
  while offset < #encoded do
    local written, write_err = fs.fs_write(fd, encoded:sub(offset + 1), offset)
    if not written or written <= 0 then
      cleanup()
      return nil, 'could not write manifest: ' .. tostring(write_err or 'short write')
    end
    offset = offset + written
  end
  local synced, sync_err = fs.fs_fsync(fd)
  if not synced then
    cleanup()
    return nil, 'could not sync manifest: ' .. tostring(sync_err)
  end
  local closed, close_err = fs.fs_close(fd)
  if not closed then
    pcall(os.remove, tmp)
    return nil, 'could not close manifest: ' .. tostring(close_err)
  end
  local ok, rename_err = fs.fs_rename(tmp, path)
  if not ok then
    pcall(os.remove, tmp)
    return nil, 'could not replace manifest: ' .. tostring(rename_err)
  end
  return true
end

--- Run a load-modify-save manifest transaction under the shared manifest lock
--- so concurrent NetBeans/JDK installers never overwrite each other's entries.
--- The callback mutates `data`; if it returns a second `err` value the save is
--- skipped and the error is propagated.
--- @param fn fun(data: table): any, string|nil
--- @param opts table|nil { lock_timeout = ms, on_wait = fun(owner) }
--- @return any result
--- @return string|nil err
function M.transaction(fn, opts)
  opts = opts or {}
  local ok_inst, installer = pcall(require, 'netbeans_lsp.installer')
  if not ok_inst or type(installer.with_lock) ~= 'function' then
    return nil, 'manifest lock unavailable'
  end
  return installer.with_lock('manifest', {
    wait_timeout = opts.lock_timeout or 30000,
    on_wait = opts.on_wait,
  }, function()
    local data, load_err = M.load()
    if load_err then
      -- Keep the corrupt file for inspection and start from a clean manifest.
      pcall(os.rename, M.path(), M.path() .. '.corrupt')
    end
    local out, fn_err = fn(data)
    if fn_err then
      return nil, fn_err
    end
    local saved, save_err = M.save(data)
    if not saved then
      return nil, save_err
    end
    if out == nil then
      return data
    end
    return out
  end)
end

--- Load, mutate, and save the manifest atomically under the manifest lock.
--- @param fn fun(data: table)
--- @param opts table|nil
--- @return table|nil data
--- @return string|nil err
function M.mutate(fn, opts)
  return M.transaction(function(data)
    fn(data)
    return data
  end, opts)
end

--- Resolve the currently selected NetBeans installation entry.
--- @param data table|nil
--- @return table|nil entry
--- @return string|nil version
function M.current_netbeans(data)
  data = data or M.load()
  local nb = type(data) == 'table' and data.netbeans or nil
  local installed = type(nb) == 'table' and nb.installed or nil
  local current = type(nb) == 'table' and nb.current or nil
  if type(current) == 'string' and M.valid_version(current) and type(installed) == 'table' then
    local entry = installed[current]
    if type(entry) == 'table' and type(entry.launcher) == 'string' then
      return entry, current
    end
  end
  return nil, type(current) == 'string' and current or nil
end

return M
