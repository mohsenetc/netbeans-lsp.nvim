--- Safe, non-destructive, one-time migration from the legacy data directory.
---
--- Runtime state under `stdpath("data")` moved to `netbeans-lsp.nvim`. On
--- first access after an upgrade, user preferences, trust decisions, and the
--- managed-installation manifest are copied only when the destination file is
--- absent. Existing files in the new directory always win, the legacy files
--- are left untouched, and each copy is published without overwriting a
--- concurrently created destination.
---
--- Completion is durable per file (including files that pre-existed in the new
--- directory), so an unrelated unreadable legacy file can be retried later
--- without making completed or newer state eligible for re-import. Rollback
--- only ever unlinks private temporary files; a shared destination is never
--- removed. Trust fails closed: the completion marker precedes publication of
--- the trust file. An unreadable legacy trust file leaves trust unset until
--- recovery, a marker failure leaves the destination untouched, and a final
--- destination link failure after the marker exists leaves trust unset across
--- restarts, requiring fresh trust decisions.

local M = {}

local LEGACY_DIR_NAME = 'nb-lsp'
local DATA_DIR_NAME = 'netbeans-lsp.nvim'
local CACHE_DIR_NAME = 'netbeans-lsp.nvim'
local MIGRATION_MARKER_NAME = '.netbeans-lsp.nvim-legacy-migration-v1'
local FILE_MARKER_DIR_NAME = '.netbeans-lsp.nvim-legacy-migration-v1.files'
local MIGRATION_MARKER_CONTENT = '{"version":1}\n'
local FILE_MARKER_CONTENT = 'done\n'

M.DATA_DIR_NAME = DATA_DIR_NAME
M.CACHE_DIR_NAME = CACHE_DIR_NAME
M.MIGRATION_MARKER_NAME = MIGRATION_MARKER_NAME
M.FILE_MARKER_DIR_NAME = FILE_MARKER_DIR_NAME

--- In-process completion cache keyed by the data directory. The durable
--- markers handle cross-process/restart completion; this avoids even marker
--- stats or legacy scans on repeated lookups during one Neovim session.
local completed = {}

local function uv()
  return vim.uv or vim.loop
end

local function join(...)
  return vim.fs.joinpath(...)
end

local function exists(path)
  return uv().fs_lstat(path) ~= nil
end

--- Path of the durable all-files migration completion marker.
--- @param data_root string|nil defaults to stdpath("data")
--- @return string
function M.marker_path(data_root)
  return join(data_root or vim.fn.stdpath('data'), MIGRATION_MARKER_NAME)
end

--- Path of the durable per-file completion marker.
--- @param data_root string|nil defaults to stdpath("data")
--- @param name string legacy file name (trust.json, manifest.json, setup-*.json)
--- @return string
function M.file_marker_path(data_root, name)
  return join(data_root or vim.fn.stdpath('data'), FILE_MARKER_DIR_NAME, name .. '.done')
end

--- Read a regular file, returning nil for missing, non-regular, or unreadable
--- paths.
--- @param path string
--- @return string|nil
local function read_regular_file(path)
  local st = uv().fs_lstat(path)
  if not st or st.type ~= 'file' then
    return nil
  end
  local fd = io.open(path, 'rb')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

--- Write a new file without ever replacing an existing destination. The
--- temporary file is published with a hard link so concurrent writers either
--- win atomically or observe the existing destination.
--- @param dst string
--- @param text string
--- @return boolean written
--- @return string|nil status nil on success, 'exists', or an error string
local function write_file_noclobber(dst, text)
  if exists(dst) then
    return false, 'exists'
  end
  local dir = vim.fs.dirname(dst)
  local ok_dir, dir_err = pcall(vim.fn.mkdir, dir, 'p')
  if not ok_dir then
    return false, tostring(dir_err)
  end
  local uvmod = uv()
  local tmp = dst .. '.legacy-tmp-' .. tostring(uvmod.os_getpid()) .. '-' .. tostring(uvmod.hrtime())
  local fd, open_err = uvmod.fs_open(tmp, 'w', 384)
  if not fd then
    return false, tostring(open_err)
  end
  local function cleanup()
    pcall(uvmod.fs_close, fd)
    pcall(uvmod.fs_unlink, tmp)
  end
  local offset = 0
  while offset < #text do
    local written = uvmod.fs_write(fd, text:sub(offset + 1), offset)
    if not written or written <= 0 then
      cleanup()
      return false, 'short write'
    end
    offset = offset + written
  end
  local synced = uvmod.fs_fsync(fd)
  local closed = uvmod.fs_close(fd)
  if not synced or not closed then
    pcall(uvmod.fs_unlink, tmp)
    return false, 'could not sync or close temporary file'
  end
  local linked = uvmod.fs_link(tmp, dst)
  pcall(uvmod.fs_unlink, tmp)
  if linked then
    return true, nil
  end
  if exists(dst) then
    return false, 'exists'
  end
  return false, 'could not publish file'
end

--- Write a durable migration marker without overwriting an existing one.
--- @param path string
--- @param content string
--- @return boolean ok
--- @return string|nil err
local function write_marker(path, content)
  local written, status = write_file_noclobber(path, content)
  if written or status == 'exists' or exists(path) then
    return true, nil
  end
  return false, status or 'could not write migration marker'
end

--- Stage a legacy file in a private temporary file in the destination
--- directory. Nothing is linked to the shared destination yet; any failure only
--- removes this private temp file.
--- @param src string
--- @param dir string
--- @return string|nil temp_path
--- @return string|nil err
local function stage_file(src, dir)
  local text = read_regular_file(src)
  if text == nil then
    return nil, 'could not read legacy file ' .. src
  end
  local ok_dir, dir_err = pcall(vim.fn.mkdir, dir, 'p')
  if not ok_dir then
    return nil, tostring(dir_err)
  end
  local uvmod = uv()
  local tmp = join(dir, 'legacy-tmp-' .. tostring(uvmod.os_getpid()) .. '-' .. tostring(uvmod.hrtime()))
  local fd, open_err = uvmod.fs_open(tmp, 'w', 384)
  if not fd then
    return nil, tostring(open_err)
  end
  local function cleanup()
    pcall(uvmod.fs_close, fd)
    pcall(uvmod.fs_unlink, tmp)
  end
  local offset = 0
  while offset < #text do
    local written = uvmod.fs_write(fd, text:sub(offset + 1), offset)
    if not written or written <= 0 then
      cleanup()
      return nil, 'short write'
    end
    offset = offset + written
  end
  local synced = uvmod.fs_fsync(fd)
  local closed = uvmod.fs_close(fd)
  if not synced or not closed then
    pcall(uvmod.fs_unlink, tmp)
    return nil, 'could not sync or close temporary file'
  end
  return tmp, nil
end

--- Publish a staged private temp file to the shared destination without
--- replacing an existing destination.
--- @param temp string
--- @param dst string
--- @return boolean published
--- @return string|nil status 'exists', an error string, or nil on success
local function publish_temp_noclobber(temp, dst)
  if exists(dst) then
    return false, 'exists'
  end
  local linked = uv().fs_link(temp, dst)
  if linked then
    return true, nil
  end
  if exists(dst) then
    return false, 'exists'
  end
  return false, 'could not publish file'
end

--- @param name string
--- @return boolean
local function is_migrated_setting(name)
  return name == 'trust.json'
    or name == 'manifest.json'
    or (name:match('^setup%-[%w._-]+%.json$') ~= nil and not name:find('%s'))
end

--- Migrate one candidate file and durably record its completion, including
--- when the destination already existed. Trust publishes its completion marker
--- before publishing the destination: marker failure only removes the private
--- temp file, and destination publication failure after the marker leaves
--- trust unset across restarts for a fresh decision. Non-trust files publish
--- the destination before the marker and never unlink a shared destination if
--- marker publication fails; retry records completion. Failed reads/publishes
--- remain retryable on later lookups/processes.
--- @param data_root string
--- @param legacy_dir string
--- @param new_dir string
--- @param name string
--- @return boolean done
--- @return boolean copied_this_call
--- @return string|nil err
local function migrate_candidate(data_root, legacy_dir, new_dir, name)
  local file_marker = M.file_marker_path(data_root, name)
  if exists(file_marker) then
    return true, false, nil
  end
  local dest_path = join(new_dir, name)
  if exists(dest_path) then
    local marked, merr = write_marker(file_marker, FILE_MARKER_CONTENT)
    return marked, false, merr
  end
  local legacy_path = join(legacy_dir, name)
  local temp, stage_err = stage_file(legacy_path, new_dir)
  if not temp then
    return false, false, stage_err
  end

  if name == 'trust.json' then
    -- Fail closed for trust: publish the completion marker before exposing
    -- the trust file. A marker failure removes only our private temp file, so
    -- an unrelated newer destination is never unlinked and trust stays unset
    -- for a later retry. If the final destination link fails after the marker
    -- exists, trust stays unset across restarts and needs a fresh decision.
    local marked, merr = write_marker(file_marker, FILE_MARKER_CONTENT)
    if not marked then
      pcall(uv().fs_unlink, temp)
      return false, false, merr
    end
    local published, publish_status = publish_temp_noclobber(temp, dest_path)
    pcall(uv().fs_unlink, temp)
    if published then
      return true, true, nil
    end
    if publish_status == 'exists' then
      -- Another process or newer state won; keep it and keep the marker.
      return true, false, nil
    end
    return false, false, publish_status
  end

  local published, publish_status = publish_temp_noclobber(temp, dest_path)
  pcall(uv().fs_unlink, temp)
  if not published then
    if publish_status ~= 'exists' then
      return false, false, publish_status
    end
    -- Another process or newer state won; record completion for it.
    local marked, merr = write_marker(file_marker, FILE_MARKER_CONTENT)
    return marked, false, merr
  end
  local marked, merr = write_marker(file_marker, FILE_MARKER_CONTENT)
  if not marked then
    -- Never unlink the shared destination: it may already have been replaced
    -- by a newer file. Retrying will see the destination and record the marker.
    return false, false, merr
  end
  return true, true, nil
end

--- Migrate legacy settings/durable metadata into the new data directory once.
--- Idempotent, cached per data root, and safe under concurrent upgrades,
--- pre-existing newer state, partial failures, and later deletion/reset.
--- @return string[] names of files copied during this call
function M.migrate_data()
  local data_root = vim.fn.stdpath('data')
  if completed[data_root] then
    return {}
  end
  local marker = M.marker_path(data_root)
  if exists(marker) then
    completed[data_root] = true
    return {}
  end
  local legacy_dir = join(data_root, LEGACY_DIR_NAME)
  if vim.fn.isdirectory(legacy_dir) ~= 1 then
    completed[data_root] = true
    return {}
  end
  local new_dir = join(data_root, DATA_DIR_NAME)
  local uvmod = uv()
  local handle = uvmod.fs_scandir(legacy_dir)
  if not handle then
    return {}
  end
  local candidates = {}
  while true do
    local name = uvmod.fs_scandir_next(handle)
    if not name then
      break
    end
    if is_migrated_setting(name) then
      local st = uvmod.fs_lstat(join(legacy_dir, name))
      if st and st.type == 'file' then
        candidates[#candidates + 1] = name
      end
    end
  end
  table.sort(candidates)
  local migrated = {}
  local all_done = true
  for _, name in ipairs(candidates) do
    local done, copied = migrate_candidate(data_root, legacy_dir, new_dir, name)
    if not done then
      all_done = false
    elseif copied then
      migrated[#migrated + 1] = name
    end
  end
  if all_done then
    local marked = write_marker(marker, MIGRATION_MARKER_CONTENT)
    if marked or exists(marker) then
      completed[data_root] = true
    end
  end
  return migrated
end

return M
