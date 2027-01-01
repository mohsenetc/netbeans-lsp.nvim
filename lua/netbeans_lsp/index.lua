--- Persistent per-project NetBeans index caches.
---
--- NetBeans stores its indexes and parsing caches under `<userdir>/var/cache`.
--- The plugin keeps that directory in a persistent per-project cache while
--- every server process still gets its own session userdir for logs, lock
--- files and Gradle configuration. Only the persistent cache directory is
--- symlinked into the session userdir, and only while this process holds an
--- exclusive advisory flock for the project cache. A second Neovim session
--- that opens the same project concurrently falls back to an isolated
--- per-session cache instead of sharing mutable NetBeans index files.
---
--- Each writable cache lives in a uniquely named generation directory. A
--- warm launch reuses the published generation only when the previous writer
--- process is dead; if a killed editor left an orphan language server alive,
--- a new generation is created so the orphan can only write to its own old
--- directory. The lock file remains fixed in the project cache directory and
--- is never unlinked.
---
--- Cache invalidation is driven by metadata stored next to the generations:
--- plugin cache schema, canonical project root, NetBeans version/launcher,
--- a fingerprint of project/dependency build files, and readiness written by
--- the actual NetBeans indexing-complete signal. Every writable session is
--- marked not-ready while in progress, so interrupted initial or warm launches
--- are rebuilt instead of being treated as complete caches.

local M = {}

local uv = vim.uv or vim.loop
local state = require('netbeans_lsp.state')
local root_mod = require('netbeans_lsp.root')

M.SCHEMA = 2

local MAX_SCAN_DEPTH = 12
local MAX_FINGERPRINT_FILES = 4000
local MAX_SCAN_ENTRIES = 50000
local MAX_FINGERPRINT_FILE_BYTES = 4 * 1024 * 1024
local generation_seq = 0

local IGNORED_DIRS = {
  ['.git'] = true,
  ['.gradle'] = true,
  ['.idea'] = true,
  ['node_modules'] = true,
  ['target'] = true,
  ['build'] = true,
  ['out'] = true,
  ['dist'] = true,
}

--- Files whose contents influence NetBeans project/dependency metadata.
M.FINGERPRINT_NAMES = {
  ['pom.xml'] = true,
  ['build.gradle'] = true,
  ['build.gradle.kts'] = true,
  ['settings.gradle'] = true,
  ['settings.gradle.kts'] = true,
  ['gradle.properties'] = true,
  ['gradle-wrapper.properties'] = true,
  ['libs.versions.toml'] = true,
  ['maven.config'] = true,
  ['jvm.config'] = true,
  ['maven-wrapper.properties'] = true,
  ['gradle.lockfile'] = true,
}

local function join(...)
  return vim.fs.joinpath(...)
end

local function canonical(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local normalized = root_mod.abspath(vim.fn.expand(path))
  local real = uv.fs_realpath(normalized) or normalized
  if #real > 1 and real:sub(-1) == '/' then
    real = real:sub(1, -2)
  end
  return real
end

local function read_file(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

local function read_json(path)
  local text = read_file(path)
  if not text then
    return nil, 'missing'
  end
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok or type(decoded) ~= 'table' then
    return nil, 'corrupt'
  end
  return decoded, nil
end

local function write_json_atomic(path, data)
  local dir = vim.fs.dirname(path)
  if not uv.fs_stat(dir) then
    local ok_dir, dir_err = pcall(vim.fn.mkdir, dir, 'p')
    if not ok_dir then
      return nil, 'could not create metadata directory: ' .. tostring(dir_err)
    end
  end
  local tmp = path .. '.tmp-' .. tostring(uv.os_getpid()) .. '-' .. tostring(uv.hrtime())
  local encoded = vim.json.encode(data) .. '\n'
  local fd, open_err = uv.fs_open(tmp, 'w', 384)
  if not fd then
    return nil, 'could not open index metadata for writing: ' .. tostring(open_err)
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
      return nil, 'could not write index metadata: ' .. tostring(write_err or 'short write')
    end
    offset = offset + written
  end
  local synced, sync_err = uv.fs_fsync(fd)
  if not synced then
    cleanup()
    return nil, 'could not sync index metadata: ' .. tostring(sync_err)
  end
  local closed, close_err = uv.fs_close(fd)
  if not closed then
    pcall(os.remove, tmp)
    return nil, 'could not close index metadata: ' .. tostring(close_err)
  end
  local moved, move_err = uv.fs_rename(tmp, path)
  if not moved then
    pcall(os.remove, tmp)
    return nil, 'could not replace index metadata: ' .. tostring(move_err)
  end
  return true
end

local function make_dir_checked(path)
  local ok, result = pcall(vim.fn.mkdir, path, 'p')
  if not ok then
    return nil, tostring(result)
  end
  local st = uv.fs_lstat(path)
  if not (st and st.type == 'directory') then
    return nil, ('could not create directory %s (mkdir returned %s)'):format(path, tostring(result))
  end
  return true
end

local function remove_tree(path)
  local st = uv.fs_lstat(path)
  if not st then
    return true
  end
  local ok, result = pcall(vim.fn.delete, path, 'rf')
  local still = uv.fs_lstat(path)
  if not ok then
    if still then
      return nil, tostring(result)
    end
    return true
  end
  if still then
    return nil, ('could not remove %s (delete returned %s)'):format(path, tostring(result))
  end
  if result ~= 0 then
    return nil, ('could not remove %s (delete returned %s)'):format(path, tostring(result))
  end
  return true
end

local function remove_file_checked(path)
  if not uv.fs_lstat(path) then
    return true
  end
  local ok, result = os.remove(path)
  if not ok and uv.fs_lstat(path) then
    return nil, ('could not remove %s: %s'):format(path, tostring(result or 'remove failed'))
  end
  if uv.fs_lstat(path) then
    return nil, ('could not remove %s'):format(path)
  end
  return true
end

-- Cross-process project-cache locks use the same advisory flock() mechanism
-- as installer locks. The lock file stays in the project cache directory so
-- deleting cache generations never removes the lock inode.
local ok_ffi, ffi = pcall(require, 'ffi')
local C
if ok_ffi then
  pcall(ffi.cdef, [[int flock(int fd, int operation);]])
  C = ffi.C
end
local LOCK_EX, LOCK_NB, LOCK_UN = 2, 4, 8
local EAGAIN = 11
local EWOULDBLOCK_MAC = 35

local held_locks = {}

local function try_flock(fd)
  if not C then
    return nil, 'file locking is unavailable (LuaJIT FFI is required)'
  end
  local rc = C.flock(fd, LOCK_EX + LOCK_NB)
  if rc == 0 then
    return true
  end
  local errno = ffi.errno()
  if errno == EAGAIN or errno == EWOULDBLOCK_MAC then
    return false, 'busy'
  end
  return nil, 'flock failed with errno ' .. tostring(errno)
end

local function acquire_project_lock(project_dir)
  if held_locks[project_dir] then
    return nil, 'busy'
  end
  if not C then
    return nil, 'file locking is unavailable (LuaJIT FFI is required)'
  end
  local ok_dir, dir_err = make_dir_checked(project_dir)
  if not ok_dir then
    return nil, dir_err
  end
  local path = join(project_dir, 'lock')
  local fd, open_err = uv.fs_open(path, 'a+', 384)
  if not fd then
    return nil, 'could not open project cache lock: ' .. tostring(open_err)
  end
  local got, ferr = try_flock(fd)
  if got then
    local token = ('%d-%d-%d'):format(uv.os_getpid(), uv.hrtime(), math.random(100000, 999999))
    local payload = vim.json.encode({
      pid = uv.os_getpid(),
      token = token,
      started_at = os.time(),
    })
    pcall(uv.fs_ftruncate, fd, 0)
    pcall(uv.fs_write, fd, payload, 0)
    local lock = { path = path, token = token, fd = fd }
    held_locks[project_dir] = lock
    return lock
  end
  pcall(uv.fs_close, fd)
  return nil, ferr
end

local function release_project_lock(lock)
  if type(lock) ~= 'table' or lock.released then
    return
  end
  lock.released = true
  if lock.fd then
    if C then
      pcall(function()
        C.flock(lock.fd, LOCK_UN)
      end)
    end
    pcall(uv.fs_close, lock.fd)
    lock.fd = nil
  end
  for project_dir, held in pairs(held_locks) do
    if held == lock then
      held_locks[project_dir] = nil
    end
  end
end

--- Root directory for persistent project index caches.
--- @return string
function M.base()
  return join(state.base(), 'projects')
end

--- Stable project cache key for a canonical project root.
--- @param root string
--- @return string
function M.project_key(root)
  return state.root_tag(canonical(root) or root)
end

--- Project cache directory (contains lock, metadata and cache generations).
--- @param root string
--- @return string
function M.project_dir(root)
  local canonical_root = canonical(root) or tostring(root)
  return join(M.base(), M.project_key(canonical_root))
end

local function valid_generation_name(name)
  return type(name) == 'string'
    and name ~= '.'
    and name ~= '..'
    and name:match('^[%w._-]+$') ~= nil
end

local function metadata_generation_path(project_dir, metadata)
  if type(metadata) == 'table' and valid_generation_name(metadata.generation) then
    return join(project_dir, metadata.generation)
  end
  return nil
end

--- Active persistent cache directory for a project root.
--- @param root string
--- @return string
function M.cache_dir(root)
  local canonical_root = canonical(root) or tostring(root)
  local project_dir = join(M.base(), state.root_tag(canonical_root))
  local metadata = read_json(join(project_dir, 'metadata.json'))
  local path = metadata_generation_path(project_dir, metadata)
  if path then
    return path
  end
  return join(project_dir, 'cache')
end

--- @param root string
--- @return string
function M.metadata_path(root)
  return join(M.project_dir(root), 'metadata.json')
end

--- Read and decode persistent index metadata for a project root.
--- @param root string
--- @return table|nil metadata
--- @return string|nil err 'missing'|'corrupt'|io error
function M.metadata(root)
  return read_json(M.metadata_path(root))
end

local function allocate_generation(project_dir)
  for _ = 1, 1000 do
    generation_seq = generation_seq + 1
    local name = ('cache-%d-%d-%d'):format(uv.os_getpid(), uv.hrtime(), generation_seq)
    local path = join(project_dir, name)
    if not uv.fs_lstat(path) then
      return name, path
    end
  end
  return nil, nil, 'could not allocate a unique persistent index cache directory'
end

local function process_alive(pid)
  if type(pid) ~= 'number' or pid <= 0 then
    return false
  end
  local ok, result, err = pcall(uv.kill, pid, 0)
  if ok and result == 0 then
    return true
  end
  if ok and type(err) == 'string' and (err:find('EPERM', 1, true) or err:find('Operation not permitted', 1, true)) then
    return true
  end
  if pid > 1 then
    local gok, gres, gerr = pcall(uv.kill, -pid, 0)
    if gok and gres == 0 then
      return true
    end
    if
      gok
      and type(gerr) == 'string'
      and (gerr:find('EPERM', 1, true) or gerr:find('Operation not permitted', 1, true))
    then
      return true
    end
  end
  return false
end

local function hash_file(path)
  local st = uv.fs_stat(path)
  if not st then
    return 'missing'
  end
  if st.type ~= 'file' then
    return tostring(st.type) .. ':' .. tostring(st.size)
  end
  if st.size > MAX_FINGERPRINT_FILE_BYTES then
    return 'large:' .. tostring(st.size) .. ':' .. tostring(st.mtime and st.mtime.sec or 0)
  end
  local text = read_file(path)
  if text == nil then
    return 'unreadable:' .. tostring(st.size) .. ':' .. tostring(st.mtime and st.mtime.sec or 0)
  end
  return vim.fn.sha256(text)
end

local function dependency_files(root)
  local files = {}
  local stack = { { dir = root, rel = '', depth = 0 } }
  local visited = {}
  local seen_entries = 0
  while #stack > 0 and #files < MAX_FINGERPRINT_FILES and seen_entries < MAX_SCAN_ENTRIES do
    local item = table.remove(stack)
    local real = uv.fs_realpath(item.dir) or item.dir
    if not visited[real] and item.depth <= MAX_SCAN_DEPTH then
      visited[real] = true
      local handle = uv.fs_scandir(item.dir)
      if handle then
        local entries = {}
        while true do
          local name, kind = uv.fs_scandir_next(handle)
          if not name then
            break
          end
          seen_entries = seen_entries + 1
          local full = join(item.dir, name)
          local lstat = uv.fs_lstat(full)
          local entry_type = lstat and lstat.type or kind
          local rel = item.rel == '' and name or (item.rel .. '/' .. name)
          if entry_type == 'link' then
            local target = uv.fs_stat(full)
            if target and target.type == 'directory' then
              entry_type = 'directory'
            elseif target and target.type == 'file' then
              entry_type = 'file'
            else
              entry_type = 'broken'
            end
          end
          if entry_type == 'directory' then
            if not IGNORED_DIRS[name] then
              entries[#entries + 1] = {
                name = name,
                type = 'directory',
                full = full,
                rel = rel,
              }
            end
          elseif entry_type == 'file' and M.FINGERPRINT_NAMES[name] then
            entries[#entries + 1] = {
              name = name,
              type = 'file',
              full = full,
              rel = rel,
            }
          end
        end
        table.sort(entries, function(a, b)
          return a.name < b.name
        end)
        for _, entry in ipairs(entries) do
          if entry.type == 'directory' then
            stack[#stack + 1] = {
              dir = entry.full,
              rel = entry.rel,
              depth = item.depth + 1,
            }
          else
            files[#files + 1] = entry
          end
        end
      end
    end
  end
  table.sort(files, function(a, b)
    return a.rel < b.rel
  end)
  return files
end

--- Fingerprint build/dependency files below a project root. Changes to these
--- files invalidate the persistent NetBeans project cache at next launch.
--- Recognized symlinked build files contribute their target content; symlinked
--- directories are traversed with realpath cycle detection and depth bounds.
--- @param root string
--- @return string fingerprint
function M.fingerprint(root)
  local canonical_root = canonical(root)
  if not canonical_root then
    return vim.fn.sha256('')
  end
  local files = dependency_files(canonical_root)
  local parts = {}
  for _, file in ipairs(files) do
    parts[#parts + 1] = file.rel .. '\0' .. hash_file(file.full)
  end
  return vim.fn.sha256(table.concat(parts, '\n'))
end

local function generation_key(version, launcher)
  if type(version) == 'string' and version ~= '' and version ~= 'unknown' then
    return 'netbeans:' .. version
  end
  return 'launcher:' .. tostring(canonical(launcher) or launcher or 'unknown')
end

local OWNER_SCHEMA = 1

local function owner_path(project_dir, generation)
  return join(project_dir, 'owners', generation .. '.json')
end

local function read_owner(project_dir, generation)
  local owner, err = read_json(owner_path(project_dir, generation))
  if owner == nil then
    return nil, err
  end
  if owner.schema ~= OWNER_SCHEMA or owner.generation ~= generation then
    return nil, 'corrupt'
  end
  return owner, nil
end

local function write_owner(project_dir, generation, owner)
  return write_json_atomic(owner_path(project_dir, generation), owner)
end

--- Sidecar ownership file path for a generation (persists across metadata changes).
--- @param root string
--- @param generation string
--- @return string|nil
function M.owner_path(root, generation)
  if not valid_generation_name(generation) then
    return nil
  end
  return owner_path(M.project_dir(root), generation)
end

--- Read the persisted per-generation ownership/exit record.
--- @param root string
--- @param generation string
--- @return table|nil owner
--- @return string|nil err
function M.generation_owner(root, generation)
  if not valid_generation_name(generation) then
    return nil, 'invalid generation'
  end
  return read_owner(M.project_dir(root), generation)
end

local function new_owner(generation, now, created_at)
  return {
    schema = OWNER_SCHEMA,
    generation = generation,
    writer_pid = nil,
    clean_exit = false,
    state = 'starting',
    created_at = created_at or now,
    updated_at = now,
  }
end

--- Check whether a generation can safely be removed by cache-clearing commands.
--- Missing/corrupt ownership and unconfirmed writers are intentionally refused.
--- @param project_dir string
--- @param generation string
--- @return boolean ok
--- @return string|nil status 'no_writer'|'dead'
--- @return string|nil reason
--- @return table|nil owner
local function generation_ownership_ok(project_dir, generation)
  local owner = read_owner(project_dir, generation)
  if not owner then
    return false, nil, 'generation ownership is missing or corrupt for ' .. generation, nil
  end
  if owner.state == 'no_writer' and owner.writer_pid == nil then
    return true, 'no_writer', nil, owner
  end
  local pid = tonumber(owner.writer_pid)
  if not pid or pid <= 0 then
    return false, nil, 'generation writer is unconfirmed for ' .. generation, owner
  end
  if process_alive(pid) then
    return false, nil, ('generation writer is still running for %s (pid %d)'):format(generation, pid), owner
  end
  return true, 'dead', nil, owner
end

local function clear_project_files(project_dir)
  local dirs = {}
  local handle = uv.fs_scandir(project_dir)
  if handle then
    while true do
      local name = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if name:match('^cache') then
        local st = uv.fs_lstat(join(project_dir, name))
        if st and (st.type == 'directory' or st.type == 'link') then
          dirs[#dirs + 1] = name
        end
      end
    end
  end
  table.sort(dirs)
  -- Validate all generation ownership before deleting anything. A generation
  -- owned by a still-live or unconfirmed writer blocks the whole clear so an
  -- orphan server can never write into a removed/recreated cache path.
  for _, name in ipairs(dirs) do
    local ok, _, reason = generation_ownership_ok(project_dir, name)
    if not ok then
      return nil, reason, 'unsafe'
    end
  end
  local meta_path = join(project_dir, 'metadata.json')
  local had_cache = #dirs > 0 or uv.fs_lstat(meta_path) ~= nil
  for _, name in ipairs(dirs) do
    local removed, remove_err = remove_tree(join(project_dir, name))
    if not removed then
      return nil, remove_err, 'fs'
    end
    local owner_removed, owner_err = remove_file_checked(owner_path(project_dir, name))
    if not owner_removed then
      return nil, owner_err, 'fs'
    end
  end
  local removed_meta, meta_err = remove_file_checked(meta_path)
  if not removed_meta then
    return nil, meta_err, 'fs'
  end
  return { cleared = had_cache, dir = project_dir }
end

--- Acquire the exclusive persistent cache for a project root.
---
--- Returns a handle on success, or nil plus a reason when persistent caching
--- is disabled, unavailable (standalone/rootless buffer), another session
--- already owns the project cache, or cache filesystem operations fail.
--- Callers fall back to an isolated per-session userdir on nil.
--- @param root string|nil
--- @param opts table|nil {
---   cfg = table, enabled = boolean, netbeans_version = string,
---   launcher = string, launcher_key = string, fingerprint = string
--- }
--- @return table|nil handle
--- @return string|nil reason
function M.acquire(root, opts)
  opts = opts or {}
  local cfg_index = opts.cfg and type(opts.cfg.index) == 'table' and opts.cfg.index or nil
  if opts.enabled == false or (cfg_index and cfg_index.enabled == false) then
    return nil, 'disabled'
  end
  local canonical_root = canonical(root)
  if not canonical_root then
    return nil, 'standalone'
  end
  local ok_project_dir, project_dir_or_err = pcall(M.project_dir, canonical_root)
  if not ok_project_dir then
    return nil, 'persistent index cache path error: ' .. tostring(project_dir_or_err)
  end
  local project_dir = project_dir_or_err
  local ok_lock, lock_or_err, lock_err = pcall(acquire_project_lock, project_dir)
  if not ok_lock then
    return nil, 'persistent index lock error: ' .. tostring(lock_or_err)
  end
  local lock = lock_or_err
  if not lock then
    if lock_err == 'busy' then
      return nil, 'busy (another session is using the persistent cache)'
    end
    return nil, lock_err
  end

  local ok_acquire, acquired, acquire_err = pcall(function()
    local meta_path = join(project_dir, 'metadata.json')
    local version = type(opts.netbeans_version) == 'string' and opts.netbeans_version ~= ''
        and opts.netbeans_version
      or 'unknown'
    local launcher_key = opts.launcher_key or generation_key(version, opts.launcher)
    local fingerprint = opts.fingerprint or M.fingerprint(canonical_root)
    local old, old_err = read_json(meta_path)
    local old_generation = type(old) == 'table' and valid_generation_name(old.generation) and old.generation or nil
    local old_cache_dir = old_generation and join(project_dir, old_generation) or nil
    local old_owner = old_generation and read_owner(project_dir, old_generation) or nil
    local old_owner_writer_pid = old_owner and tonumber(old_owner.writer_pid) or nil
    local old_writer_running = old_owner_writer_pid ~= nil and process_alive(old_owner_writer_pid)
    local old_safe_delete = false
    if old_owner then
      if old_owner.state == 'no_writer' and old_owner.writer_pid == nil then
        old_safe_delete = true
      elseif old_owner_writer_pid ~= nil and not old_writer_running then
        old_safe_delete = true
      end
    end

    local invalid_reason
    if old == nil then
      invalid_reason = old_err == 'corrupt' and 'corrupt metadata' or 'first run'
    elseif old.schema ~= M.SCHEMA then
      invalid_reason = 'cache schema changed'
    elseif old.root ~= canonical_root then
      invalid_reason = 'project root changed'
    elseif old.netbeans_version ~= version then
      invalid_reason = 'NetBeans version changed'
    elseif old.launcher_key ~= launcher_key then
      invalid_reason = 'launcher changed'
    elseif old.fingerprint ~= fingerprint then
      invalid_reason = 'build files changed'
    else
      local cache_stat = old_cache_dir and uv.fs_lstat(old_cache_dir) or nil
      if not (cache_stat and cache_stat.type == 'directory') then
        invalid_reason = 'cache missing'
      elseif old.ready ~= true then
        invalid_reason = 'cache incomplete'
      elseif not old_owner then
        invalid_reason = 'cache ownership unknown'
      elseif old_owner.writer_pid ~= old.writer_pid then
        invalid_reason = 'cache ownership mismatch'
      elseif old_owner_writer_pid == nil then
        invalid_reason = 'cache writer unknown'
      elseif old_writer_running then
        invalid_reason = 'previous writer still running'
      elseif old_owner.state ~= 'exited_clean' or old_owner.clean_exit ~= true or old.clean_exit ~= true then
        invalid_reason = 'writer exit not confirmed'
      end
    end

    local now = os.time()
    local cache_hit = invalid_reason == nil
    local metadata, cache_dir, generation
    if invalid_reason then
      -- Remove an old generation only when its persisted owner record confirms
      -- its writer is dead (or that no writer was ever started). Live,
      -- unconfirmed or foreign generations are left untouched and a new unique
      -- generation is used so an orphan can never write into the new cache.
      if old_safe_delete and old_cache_dir and uv.fs_lstat(old_cache_dir) then
        local removed, remove_err = remove_tree(old_cache_dir)
        if not removed then
          return nil, remove_err
        end
        local owner_removed, owner_err = remove_file_checked(owner_path(project_dir, old_generation))
        if not owner_removed then
          return nil, owner_err
        end
      end
      local gen_err
      generation, cache_dir, gen_err = allocate_generation(project_dir)
      if not generation then
        return nil, gen_err
      end
      local dir_ok, dir_err = make_dir_checked(cache_dir)
      if not dir_ok then
        return nil, dir_err
      end
      local owner = new_owner(generation, now)
      local owner_ok, owner_err = write_owner(project_dir, generation, owner)
      if not owner_ok then
        pcall(remove_tree, cache_dir)
        return nil, owner_err
      end
      metadata = {
        schema = M.SCHEMA,
        root = canonical_root,
        netbeans_version = version,
        launcher_key = launcher_key,
        launcher = opts.launcher,
        fingerprint = fingerprint,
        generation = generation,
        created_at = now,
        updated_at = now,
        opens = 1,
        ready = false,
        clean_exit = false,
        writer_pid = nil,
        reason = invalid_reason,
      }
    else
      generation = old.generation
      cache_dir = old_cache_dir
      local owner = new_owner(generation, now, old_owner and old_owner.created_at or nil)
      local owner_ok, owner_err = write_owner(project_dir, generation, owner)
      if not owner_ok then
        return nil, owner_err
      end
      metadata = old
      metadata.schema = M.SCHEMA
      metadata.root = canonical_root
      metadata.netbeans_version = version
      metadata.launcher_key = launcher_key
      metadata.launcher = opts.launcher
      metadata.fingerprint = fingerprint
      metadata.updated_at = now
      metadata.opens = (tonumber(metadata.opens) or 0) + 1
      metadata.ready = false
      metadata.ready_at = nil
      metadata.clean_exit = false
      metadata.clean_exit_at = nil
      metadata.writer_pid = nil
      metadata.reason = opts.reason or 'cache reused'
    end
    local saved, save_err = write_json_atomic(meta_path, metadata)
    if not saved then
      if invalid_reason then
        pcall(remove_tree, cache_dir)
        pcall(remove_file_checked, owner_path(project_dir, generation))
      end
      return nil, save_err
    end
    return {
      root = canonical_root,
      key = M.project_key(canonical_root),
      project_dir = project_dir,
      generation = generation,
      cache_dir = cache_dir,
      metadata_path = meta_path,
      lock = lock,
      netbeans_version = version,
      launcher_key = launcher_key,
      fingerprint = fingerprint,
      cache_hit = cache_hit,
      reason = invalid_reason or metadata.reason,
      metadata = metadata,
      released = false,
    }
  end)

  if not ok_acquire then
    release_project_lock(lock)
    return nil, 'persistent index cache error: ' .. tostring(acquired)
  end
  if not acquired then
    release_project_lock(lock)
    return nil, acquire_err
  end
  return acquired
end

--- Mark that a server process may have been spawned for this cache handle.
--- Prevents release() from classifying an unrecorded writer as "no writer"
--- when the process was started but its pid was not yet published.
--- @param handle table|nil
--- @return boolean
function M.expect_writer(handle)
  if type(handle) ~= 'table' or handle.released then
    return false
  end
  handle.writer_expected = true
  return true
end

--- Record the actual server process pid that writes this cache generation.
--- Ownership is persisted per generation so later metadata updates or
--- successor generations cannot lose track of an old live writer.
--- @param handle table|nil
--- @param pid integer|nil
--- @return boolean ok
--- @return string|nil err
function M.set_writer(handle, pid)
  if type(handle) ~= 'table' or handle.released then
    return false, 'persistent cache handle is not active'
  end
  if type(pid) ~= 'number' or pid <= 0 then
    return false, 'server process id is unavailable'
  end
  local metadata = read_json(handle.metadata_path)
  if not metadata then
    return false, 'persistent index metadata is unavailable'
  end
  if metadata.generation ~= handle.generation then
    return false, 'persistent index metadata generation changed'
  end
  local owner = read_owner(handle.project_dir, handle.generation)
  if not owner then
    return false, 'persistent index generation ownership is unavailable'
  end
  local now = os.time()
  owner.writer_pid = pid
  owner.clean_exit = false
  owner.state = 'active'
  owner.updated_at = now
  local owner_ok, owner_err = write_owner(handle.project_dir, handle.generation, owner)
  if not owner_ok then
    return false, owner_err
  end
  metadata.writer_pid = pid
  metadata.clean_exit = false
  metadata.clean_exit_at = nil
  metadata.updated_at = now
  local saved, save_err = write_json_atomic(handle.metadata_path, metadata)
  if not saved then
    return false, save_err
  end
  handle.writer_pid = pid
  handle.metadata = metadata
  handle.clean_exit = false
  if handle.indexing_complete then
    M.mark_ready(handle)
  end
  return true
end

--- Publish readiness only after the actual indexing-complete signal, and only
--- when this session's writer pid and generation ownership match.
--- @param handle table|nil
--- @return boolean
function M.mark_ready(handle)
  if type(handle) ~= 'table' or handle.released then
    return false
  end
  if type(handle.writer_pid) ~= 'number' or handle.writer_pid <= 0 then
    return false
  end
  local metadata = read_json(handle.metadata_path)
  if not metadata or metadata.generation ~= handle.generation then
    return false
  end
  if metadata.writer_pid ~= handle.writer_pid then
    return false
  end
  local owner = read_owner(handle.project_dir, handle.generation)
  if not owner or owner.writer_pid ~= handle.writer_pid then
    return false
  end
  if metadata.ready == true then
    return true
  end
  local now = os.time()
  metadata.writer_pid = handle.writer_pid
  metadata.ready = true
  metadata.ready_at = now
  metadata.updated_at = now
  local saved = write_json_atomic(handle.metadata_path, metadata)
  if saved then
    handle.metadata = metadata
  end
  return saved == true
end

--- Record how the language-server writer exited before ownership is released.
--- Warm cache reuse requires both indexing completion and a clean exit
--- (code 0, no terminating signal). Abrupt exits leave clean_exit=false so the
--- next acquisition rejects the generation even when indexing had completed.
--- @param handle table|nil
--- @param code integer|nil
--- @param signal integer|nil
--- @return boolean ok
--- @return string|nil err
function M.mark_exit(handle, code, signal)
  if type(handle) ~= 'table' or handle.released then
    return false, 'persistent cache handle is not active'
  end
  local clean = code == 0 and (signal == 0 or signal == nil)
  handle.exit_recorded = true
  handle.clean_exit = clean
  local now = os.time()
  local owner = read_owner(handle.project_dir, handle.generation)
  if not owner then
    return false, 'persistent index generation ownership is unavailable'
  end
  owner.clean_exit = clean
  owner.state = clean and 'exited_clean' or 'exited_unclean'
  owner.updated_at = now
  local owner_ok, owner_err = write_owner(handle.project_dir, handle.generation, owner)
  if not owner_ok then
    return false, owner_err
  end
  local metadata = read_json(handle.metadata_path)
  if not metadata or metadata.generation ~= handle.generation then
    return false, 'persistent index metadata is unavailable'
  end
  metadata.clean_exit = clean
  metadata.clean_exit_at = clean and now or nil
  metadata.updated_at = now
  local saved, save_err = write_json_atomic(handle.metadata_path, metadata)
  if not saved then
    return false, save_err
  end
  handle.metadata = metadata
  return true
end

--- Link a session's `var/cache` directory to the acquired persistent cache.
--- Logs and configuration remain in the isolated session userdir.
--- @param handle table
--- @param session table from state.new_launch()
--- @return boolean|nil ok
--- @return string|nil err
function M.attach_session(handle, session)
  if type(handle) ~= 'table' or handle.released then
    return nil, 'persistent cache handle is not active'
  end
  if type(session) ~= 'table' or type(session.userdir) ~= 'string' then
    return nil, 'invalid session'
  end
  local ok_attach, attached, attach_err = pcall(function()
    local var_dir = join(session.userdir, 'var')
    local dir_ok, dir_err = make_dir_checked(var_dir)
    if not dir_ok then
      return nil, dir_err
    end
    local link_path = join(var_dir, 'cache')
    if uv.fs_lstat(link_path) then
      local removed, remove_err = remove_tree(link_path)
      if not removed then
        return nil, remove_err
      end
    end
    local ok_link, link_res, link_err = pcall(uv.fs_symlink, handle.cache_dir, link_path, { dir = true })
    if not ok_link then
      return nil, 'could not link persistent index cache: ' .. tostring(link_res)
    end
    if not link_res and link_err then
      return nil, 'could not link persistent index cache: ' .. tostring(link_err)
    end
    if not uv.fs_lstat(link_path) then
      return nil, 'could not verify persistent index cache symlink'
    end
    session.index = handle
    session.index_mode = 'persistent'
    session.cache_hit = handle.cache_hit
    session.index_reason = handle.reason
    session.cache_dir = handle.cache_dir
    session.cache_link = link_path
    session.cache_key = handle.key
    session.generation = handle.generation
    session.on_indexed = function()
      handle.indexing_complete = true
      M.mark_ready(handle)
    end
    session.release_index = function()
      M.release_session(session)
    end
    return true
  end)
  if not ok_attach then
    return nil, 'persistent index cache link error: ' .. tostring(attached)
  end
  if not attached then
    return nil, attach_err
  end
  return true
end

--- Release a persistent cache handle.
--- @param handle table|nil
function M.release(handle)
  if type(handle) ~= 'table' or handle.released then
    return
  end
  if not handle.exit_recorded and handle.writer_pid == nil and not handle.writer_expected then
    local owner = read_owner(handle.project_dir, handle.generation)
    if owner and owner.state == 'starting' and owner.writer_pid == nil then
      owner.state = 'no_writer'
      owner.clean_exit = false
      owner.updated_at = os.time()
      pcall(write_owner, handle.project_dir, handle.generation, owner)
    end
  end
  handle.released = true
  if handle.lock then
    release_project_lock(handle.lock)
    handle.lock = nil
  end
end

--- Release the persistent cache held by a session, if any.
--- @param session table|nil
function M.release_session(session)
  if type(session) ~= 'table' then
    return
  end
  if type(session.stop_pid_watch) == 'function' then
    pcall(session.stop_pid_watch)
    session.stop_pid_watch = nil
  end
  local handle = session.index
  session.index = nil
  session.on_indexed = nil
  session.release_index = nil
  if handle then
    M.release(handle)
  end
end

--- Clear the persistent cache generations and metadata for one project root.
--- The lock file and project cache directory remain so concurrent processes
--- cannot race on a newly-created lock inode.
--- @param root string|nil
--- @param opts table|nil { wait_timeout = ms }
--- @return boolean|nil ok
--- @return table|string|nil result_or_err
function M.clear(root, opts)
  opts = opts or {}
  local canonical_root = canonical(root)
  if not canonical_root then
    return nil, 'no project root'
  end
  local project_dir = M.project_dir(canonical_root)
  if vim.fn.isdirectory(project_dir) ~= 1 then
    return true, { cleared = false, dir = project_dir }
  end
  local timeout = tonumber(opts.wait_timeout) or 0
  local deadline = uv.now() + timeout
  local lock
  while true do
    local err
    lock, err = acquire_project_lock(project_dir)
    if lock then
      break
    end
    if err ~= 'busy' then
      return nil, err
    end
    if uv.now() >= deadline then
      return nil, 'persistent index cache is in use by an active session'
    end
    local ok_wait, wait_code = vim.wait(25)
    if not ok_wait and wait_code == -2 then
      return nil, 'cache clear interrupted'
    end
  end
  local ok_run, cleared, clear_err, clear_kind = pcall(clear_project_files, project_dir)
  release_project_lock(lock)
  if not ok_run then
    return nil, 'persistent index cache clear error: ' .. tostring(cleared)
  end
  if not cleared then
    return nil, clear_err
  end
  return true, cleared
end

--- Clear all persistent project caches. Caches currently locked by another
--- live session are skipped rather than removed underneath that session.
--- @return table { cleared = integer, skipped = string[], errors = string[] }
function M.clear_all()
  local base = M.base()
  local result = { cleared = 0, skipped = {}, errors = {} }
  local handle = uv.fs_scandir(base)
  if not handle then
    return result
  end
  local names = {}
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    local path = join(base, name)
    local st = uv.fs_lstat(path)
    if kind == 'directory' or (st and st.type == 'directory') then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local project_dir = join(base, name)
    local lock, err = acquire_project_lock(project_dir)
    if lock then
      local ok_run, cleared, clear_err, clear_kind = pcall(clear_project_files, project_dir)
      release_project_lock(lock)
      if not ok_run then
        result.errors[#result.errors + 1] = tostring(project_dir) .. ': ' .. tostring(cleared)
      elseif not cleared then
        if clear_kind == 'unsafe' then
          result.skipped[#result.skipped + 1] = project_dir
        else
          result.errors[#result.errors + 1] = tostring(project_dir) .. ': ' .. tostring(clear_err)
        end
      elseif cleared.cleared then
        result.cleared = result.cleared + 1
      end
    elseif err == 'busy' then
      result.skipped[#result.skipped + 1] = project_dir
    else
      result.errors[#result.errors + 1] = tostring(project_dir) .. ': ' .. tostring(err)
    end
  end
  return result
end

return M
