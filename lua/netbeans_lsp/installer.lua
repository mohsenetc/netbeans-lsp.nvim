--- Managed Apache NetBeans installation.
---
--- Layout (under `stdpath("data")/netbeans-lsp.nvim`):
---   netbeans/<version>/          extracted headless bundle (bin/nbcode)
---   downloads/                   verified archives and resumable `.part` files
---   locks/                       cross-process installation locks
---   manifest.json                installed versions, current selection, rollback
---
--- Existing local installations (`launcher`, NETBEANS_LSP, or `nbcode` on
--- PATH) always take precedence over the managed bundle.

local M = {}

local config = require('netbeans_lsp.config')
local state = require('netbeans_lsp.state')
local platform = require('netbeans_lsp.platform')
local download = require('netbeans_lsp.download')
local manifest = require('netbeans_lsp.manifest')
local progress = require('netbeans_lsp.progress')
local jdk = require('netbeans_lsp.jdk')

local uv = vim.uv or vim.loop

local held_locks = {}
local active_task = nil

local function read_text(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

--- Read and parse a lock file. Returns nil when the file is missing or corrupt.
--- @param path string
--- @return table|nil owner
local function read_lock_file(path)
  local text = read_text(path)
  if not text or text == '' then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok or type(decoded) ~= 'table' then
    return nil
  end
  return decoded
end

--- Cross-process locks use advisory `flock()` on an open file descriptor. The
--- lock is tied to the live process/file description: if a Neovim process is
--- interrupted or killed, the kernel releases the lock immediately, so there
--- is no stale-owner unlink race between contenders. Lock files themselves
--- stay in place (unlinking a lock file creates a new-inode race).
local ok_ffi, ffi = pcall(require, 'ffi')
local C
if ok_ffi then
  pcall(ffi.cdef, [[int flock(int fd, int operation);]])
  C = ffi.C
end
local LOCK_EX, LOCK_NB, LOCK_UN = 2, 4, 8
local EAGAIN = 11
local EWOULDBLOCK_MAC = 35

--- @param name string
--- @return string
local function lock_path(name)
  local paths = state.data_paths()
  vim.fn.mkdir(paths.locks, 'p')
  return vim.fs.joinpath(paths.locks, name .. '.lock')
end

--- @param fd integer
--- @return boolean|nil ok
--- @return string|nil err 'busy' when held by another open file description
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

--- @param fd integer
--- @param name string
--- @param token string
local function write_lock_metadata(fd, name, token)
  local payload = vim.json.encode({
    pid = uv.os_getpid(),
    token = token,
    name = name,
    started_at = os.time(),
  })
  pcall(uv.fs_ftruncate, fd, 0)
  pcall(uv.fs_write, fd, payload, 0)
end

--- Acquire an exclusive cross-process lock for a managed component.
--- @param name string
--- @param opts table|nil { wait_timeout = ms, on_wait = fun(owner) }
--- @return table|nil lock
--- @return string|nil err
function M.acquire_lock(name, opts)
  opts = opts or {}
  if held_locks[name] then
    return nil, ('installation lock %q is already held by this Neovim instance'):format(name)
  end
  if not C then
    return nil, 'file locking is unavailable (LuaJIT FFI is required)'
  end
  local path = lock_path(name)
  local fd, open_err = uv.fs_open(path, 'a+', 384)
  if not fd then
    return nil, ('could not open lock %s: %s'):format(path, tostring(open_err))
  end
  local token = ('%d-%d-%d'):format(uv.os_getpid(), uv.hrtime(), math.random(100000, 999999))
  local timeout = opts.wait_timeout
  if timeout == nil then
    timeout = 600000
  end
  local deadline = uv.now() + timeout
  local told_wait = false
  while true do
    local got, ferr = try_flock(fd)
    if got then
      write_lock_metadata(fd, name, token)
      local lock = { path = path, token = token, name = name, fd = fd }
      held_locks[name] = lock
      return lock
    elseif ferr ~= 'busy' then
      pcall(uv.fs_close, fd)
      return nil, ferr
    end
    local owner = read_lock_file(path)
    if not told_wait and opts.on_wait then
      told_wait = true
      pcall(opts.on_wait, owner)
    end
    if uv.now() >= deadline then
      pcall(uv.fs_close, fd)
      local who = owner and owner.pid and (' (held by pid ' .. tostring(owner.pid) .. ')') or ''
      return nil, ('timed out waiting for installation lock %q%s'):format(name, who)
    end
    local ok_wait, code = vim.wait(50)
    if not ok_wait and code == -2 then
      pcall(uv.fs_close, fd)
      return nil, 'lock acquisition interrupted'
    end
  end
end

--- @param lock table|nil
function M.release_lock(lock)
  if type(lock) ~= 'table' then
    return
  end
  if lock.fd and C then
    pcall(function()
      C.flock(lock.fd, LOCK_UN)
    end)
  end
  if lock.fd then
    pcall(uv.fs_close, lock.fd)
    lock.fd = nil
  end
  if lock.name and held_locks[lock.name] == lock then
    held_locks[lock.name] = nil
  end
end

--- Async variant of acquire_lock. Callback runs scheduled on the main loop.
--- @param name string
--- @param opts table|nil { wait_timeout = ms, on_wait = fun(owner), is_cancelled = fun():boolean }
--- @param cb fun(lock: table|nil, err: string|nil)
function M.acquire_lock_async(name, opts, cb)
  opts = opts or {}
  local done = false
  local function finish(lock, err)
    if done then
      if lock then
        M.release_lock(lock)
      end
      return
    end
    done = true
    vim.schedule(function()
      cb(lock, err)
    end)
  end
  if held_locks[name] then
    finish(nil, ('installation lock %q is already held by this Neovim instance'):format(name))
    return
  end
  if not C then
    finish(nil, 'file locking is unavailable (LuaJIT FFI is required)')
    return
  end
  local ok_path, path = pcall(lock_path, name)
  if not ok_path then
    finish(nil, 'could not prepare lock directory: ' .. tostring(path))
    return
  end
  local fd, open_err = uv.fs_open(path, 'a+', 384)
  if not fd then
    finish(nil, ('could not open lock %s: %s'):format(path, tostring(open_err)))
    return
  end
  local token = ('%d-%d-%d'):format(uv.os_getpid(), uv.hrtime(), math.random(100000, 999999))
  local timeout = opts.wait_timeout
  if timeout == nil then
    timeout = 600000
  end
  local deadline = uv.now() + timeout
  local told_wait = false
  local safe_step
  local function step()
    if done then
      pcall(uv.fs_close, fd)
      return
    end
    if opts.is_cancelled and opts.is_cancelled() then
      pcall(uv.fs_close, fd)
      finish(nil, 'installation cancelled')
      return
    end
    local got, ferr = try_flock(fd)
    if got then
      write_lock_metadata(fd, name, token)
      local lock = { path = path, token = token, name = name, fd = fd }
      held_locks[name] = lock
      finish(lock)
      return
    elseif ferr ~= 'busy' then
      pcall(uv.fs_close, fd)
      finish(nil, ferr)
      return
    end
    local owner = read_lock_file(path)
    if not told_wait and opts.on_wait then
      told_wait = true
      pcall(opts.on_wait, owner)
    end
    if uv.now() >= deadline then
      pcall(uv.fs_close, fd)
      local who = owner and owner.pid and (' (held by pid ' .. tostring(owner.pid) .. ')') or ''
      finish(nil, ('timed out waiting for installation lock %q%s'):format(name, who))
      return
    end
    vim.defer_fn(safe_step, 50)
  end
  safe_step = function()
    local ok, err = pcall(step)
    if not ok then
      pcall(uv.fs_close, fd)
      finish(nil, tostring(err))
    end
  end
  vim.schedule(safe_step)
end

--- Run `fn` while holding the named lock, always releasing it afterwards.
--- @param name string
--- @param opts table|nil
--- @param fn fun(): any, string|nil
--- @return any result
--- @return string|nil err
function M.with_lock(name, opts, fn)
  local lock, err = M.acquire_lock(name, opts)
  if not lock then
    return nil, err
  end
  local ok, result, result_err = pcall(fn)
  M.release_lock(lock)
  if not ok then
    return nil, tostring(result)
  end
  return result, result_err
end

--- @param launcher string
--- @return string|nil root
local function bundle_root(launcher)
  local real = uv.fs_realpath(launcher) or launcher
  local bin_dir = vim.fs.dirname(real)
  if vim.fs.basename(bin_dir) == 'bin' then
    return vim.fs.dirname(bin_dir)
  end
  return nil
end

--- Validate the structure of a headless NetBeans bundle.
--- @param launcher string|nil
--- @return table|nil info { launcher, root }
--- @return string|nil err
function M.validate_bundle(launcher)
  if type(launcher) ~= 'string' or launcher == '' then
    return nil, 'launcher path is empty'
  end
  if vim.fn.executable(launcher) ~= 1 then
    return nil, 'launcher is not executable: ' .. launcher
  end
  local root = bundle_root(launcher)
  if not root or vim.fn.isdirectory(vim.fs.joinpath(root, 'platform')) ~= 1 then
    return nil, 'not a NetBeans server bundle (missing platform/): ' .. tostring(root or launcher)
  end
  local lsp_jar = vim.fs.joinpath(root, 'java', 'modules', 'org-netbeans-modules-java-lsp-server.jar')
  if vim.fn.filereadable(lsp_jar) ~= 1 then
    return nil, 'bundle is missing java/modules/org-netbeans-modules-java-lsp-server.jar'
  end
  return {
    launcher = uv.fs_realpath(launcher) or launcher,
    root = root,
  }
end

--- Ensure `<root>/bin/nbcode` is executable after extraction.
--- @param launcher string
local function ensure_executable(launcher)
  if vim.fn.filereadable(launcher) == 1 and vim.fn.executable(launcher) ~= 1 then
    pcall(uv.fs_chmod, launcher, 493) -- 0755
  end
end

--- Validate a launcher path after ensuring it is executable.
--- @param launcher string
--- @return table|nil info
local function chmod_and_validate(launcher)
  ensure_executable(launcher)
  return M.validate_bundle(launcher)
end

--- @param bundle_root_dir string
--- @return string|nil version
function M.detect_version(bundle_root_dir)
  if vim.fn.executable('unzip') ~= 1 then
    return nil
  end
  local jars = {
    vim.fs.joinpath(bundle_root_dir, 'platform', 'modules', 'org-netbeans-modules-masterfs.jar'),
    vim.fs.joinpath(bundle_root_dir, 'java', 'modules', 'org-netbeans-modules-java-lsp-server.jar'),
  }
  for _, jar in ipairs(jars) do
    if vim.fn.filereadable(jar) == 1 then
      local res = vim.system({ 'unzip', '-p', jar, 'META-INF/MANIFEST.MF' }, { text = true }):wait()
      if res.code == 0 then
        local build = (res.stdout or ''):match('OpenIDE%-Module%-Build%-Version:%s*([^\r\n]+)')
        if build then
          local version = build:match('^(%d+%.%d+%.%d+)')
          if version then
            return version
          end
        end
      end
    end
  end
  return nil
end

--- Download specification for a NetBeans version.
---
--- Custom URL/checksum overrides are bound to the configured release
--- (`netbeans.version`, defaulting to the pinned version). Installing a
--- different version uses the official Apache URL for that version and fetches
--- its `.sha512` sidecar instead of relabeling the configured artifact.
--- @param version string|nil
--- @param cfg table|nil resolved plugin config
--- @return table|nil { version, url, filename, sha512, checksum_url }
--- @return string|nil err
function M.spec_for_version(version, cfg)
  cfg = cfg or {}
  local ns = type(cfg.netbeans) == 'table' and cfg.netbeans or {}
  local configured_version = tostring(ns.version or config.NETBEANS_VERSION)
  version = tostring(version or configured_version)
  if not manifest.valid_version(version) then
    return nil, ('invalid NetBeans version selector %q'):format(tostring(version))
  end
  if not manifest.valid_version(configured_version) then
    return nil, ('invalid configured NetBeans version %q'):format(tostring(configured_version))
  end
  local function official(v)
    return ('https://downloads.apache.org/netbeans/netbeans-vscode-ext/%s/apache-netbeans-java-%s.vsix'):format(
      v,
      v
    )
  end
  local url, sha512
  if version == configured_version then
    if ns.url ~= nil and ns.url ~= '' then
      url = ns.url
      sha512 = ns.sha512
    elseif version == config.NETBEANS_VERSION then
      url = config.NETBEANS_VSIX_URL
      sha512 = ns.sha512 or config.NETBEANS_VSIX_SHA512
    else
      url = official(version)
      sha512 = ns.sha512
    end
  else
    url = official(version)
  end
  if type(url) ~= 'string' or url == '' then
    return nil, 'NetBeans download URL is empty'
  end
  local base = vim.fs.basename(url)
  local filename = base:match('%.vsix$') and base or ('apache-netbeans-java-' .. version .. '.vsix')
  return {
    version = version,
    url = url,
    filename = filename,
    sha512 = sha512,
    checksum_url = url .. '.sha512',
  }
end

--- Find a valid managed installation without downloading anything.
--- @param cfg table|nil
--- @param version string|nil target version (defaults to manifest current/pinned)
--- @return table|nil info
function M.find_managed(cfg, version)
  cfg = cfg or {}
  if version ~= nil and not manifest.valid_version(tostring(version)) then
    return nil
  end
  local paths = state.data_paths()
  local data = manifest.load()
  local entry, current = manifest.current_netbeans(data)
  if entry and (version == nil or tostring(version) == current) then
    local valid = M.validate_bundle(entry.launcher)
    if valid then
      return {
        launcher = valid.launcher,
        source = 'managed (' .. tostring(current) .. ')',
        version = current,
        bundle_root = valid.root,
        managed = true,
        installed = false,
      }
    end
  end
  -- When resolving the default selection (no explicit target version), a
  -- broken manifest selection must not silently fall back: ensure_netbeans
  -- needs to acquire the lock and reconcile the selection.
  if version == nil and current ~= nil then
    return nil
  end

  local candidates = {}
  local seen = {}
  local function add(candidate)
    if candidate ~= nil then
      candidate = tostring(candidate)
      if manifest.valid_version(candidate) and not seen[candidate] then
        seen[candidate] = true
        candidates[#candidates + 1] = candidate
      end
    end
  end
  add(version)
  add(current)
  add(cfg.netbeans and cfg.netbeans.version)
  add(config.NETBEANS_VERSION)
  for _, candidate in ipairs(candidates) do
    local installed_entry = data.netbeans.installed[candidate]
    if installed_entry and type(installed_entry.launcher) == 'string' then
      local valid = M.validate_bundle(installed_entry.launcher)
      if valid then
        return {
          launcher = valid.launcher,
          source = 'managed (' .. candidate .. ')',
          version = candidate,
          bundle_root = valid.root,
          path = installed_entry.path or valid.root,
          managed = true,
          installed = false,
          untracked = true,
        }
      end
    end
    local target_dir = vim.fs.joinpath(paths.netbeans, candidate)
    local target_launcher = vim.fs.joinpath(target_dir, 'bin', 'nbcode')
    if vim.fn.executable(target_launcher) == 1 then
      local valid = M.validate_bundle(target_launcher)
      if valid then
        return {
          launcher = valid.launcher,
          source = 'managed (' .. candidate .. ')',
          version = candidate,
          bundle_root = valid.root,
          path = target_dir,
          managed = true,
          installed = false,
          untracked = true,
        }
      end
    end
  end
  return nil
end

--- Resolve the launcher according to the documented precedence.
--- @param cfg table|nil
--- @param opts table|nil { launcher = explicit path override }
--- @return table|nil info
--- @return string|nil err
function M.find_launcher(cfg, opts)
  cfg = cfg or {}
  opts = opts or {}
  local explicit = opts.launcher
  if explicit == nil or explicit == '' then
    explicit = cfg.launcher
  end
  if explicit ~= nil and explicit ~= '' then
    local expanded = config.expand_path(explicit) or tostring(explicit)
    local launcher = vim.fn.exepath(expanded)
    if launcher == '' then
      return nil, 'NetBeans LSP launcher not found: ' .. expanded
    end
    return {
      launcher = launcher,
      source = 'setup({ launcher = ... })',
      explicit = true,
      managed = false,
    }
  end
  if vim.env.NETBEANS_LSP and vim.env.NETBEANS_LSP ~= '' then
    local expanded = vim.fn.expand(vim.env.NETBEANS_LSP)
    local launcher = vim.fn.exepath(expanded)
    if launcher == '' then
      return nil, 'NetBeans LSP launcher not found from NETBEANS_LSP: ' .. expanded
    end
    return {
      launcher = launcher,
      source = 'NETBEANS_LSP',
      explicit = true,
      managed = false,
    }
  end
  local path_launcher = vim.fn.exepath('nbcode')
  if path_launcher ~= '' then
    return {
      launcher = path_launcher,
      source = 'PATH (nbcode)',
      explicit = false,
      managed = false,
    }
  end
  local managed = M.find_managed(cfg)
  if managed then
    return managed
  end
  return nil, 'NetBeans LSP launcher not found'
end

--- @param label string
--- @return fun(info: table)
local function progress_reporter(label)
  return function(info)
    local text = label .. ' ' .. platform.human_bytes(info.received)
    if info.total then
      text = text .. ' / ' .. platform.human_bytes(info.total)
    end
    if info.percent then
      text = text .. (' (%d%%)'):format(math.floor(info.percent))
    end
    progress.install_progress(text, info.percent)
  end
end

--- Finalize an already-extracted staging directory. The previous installation
--- is kept as a `.old-*` backup until the new bundle is validated and the
--- manifest is committed; on any failure the backup is restored.
--- @param staging string
--- @param version string
--- @param opts table|nil { force = boolean, record = boolean, checksum = string }
--- @return table|nil result
--- @return string|nil err
function M._finish_install_staging(staging, version, opts)
  opts = opts or {}
  version = tostring(version)
  if not manifest.valid_version(version) then
    vim.fn.delete(staging, 'rf')
    return nil, ('invalid NetBeans version selector %q'):format(version)
  end
  local paths = state.ensure_data_dirs()
  local target = vim.fs.joinpath(paths.netbeans, version)
  local target_launcher = vim.fs.joinpath(target, 'bin', 'nbcode')
  local function cleanup()
    vim.fn.delete(staging, 'rf')
  end
  local source = vim.fs.joinpath(staging, 'extension', 'nbcode')
  if vim.fn.isdirectory(source) ~= 1 then
    cleanup()
    return nil, 'archive did not contain extension/nbcode'
  end
  local staged_launcher = vim.fs.joinpath(source, 'bin', 'nbcode')
  if not chmod_and_validate(staged_launcher) then
    cleanup()
    return nil, 'archive does not contain a valid NetBeans server bundle (expected extension/nbcode/bin/nbcode)'
  end

  local backup
  if vim.fn.isdirectory(target) == 1 or vim.fn.filereadable(target) == 1 then
    backup = target .. '.old-' .. tostring(uv.os_getpid()) .. '-' .. tostring(uv.hrtime())
    local moved, move_err = uv.fs_rename(target, backup)
    if not moved then
      cleanup()
      return nil, 'could not move existing installation aside: ' .. tostring(move_err)
    end
  end
  local ok_move, move_err = uv.fs_rename(source, target)
  if not ok_move then
    if backup then
      uv.fs_rename(backup, target)
    end
    cleanup()
    return nil, 'could not move extracted bundle into place: ' .. tostring(move_err)
  end
  local installed = chmod_and_validate(target_launcher)
  if not installed then
    vim.fn.delete(target, 'rf')
    if backup then
      uv.fs_rename(backup, target)
    end
    cleanup()
    return nil, 'installed bundle failed validation'
  end

  local result = {
    launcher = installed.launcher,
    bundle_root = installed.root,
    path = target,
    version = version,
    checksum = opts.checksum,
    installed_at = os.time(),
    installed = true,
  }
  if opts.record ~= false then
    local saved, save_err = M.record_netbeans(result)
    if not saved then
      vim.fn.delete(target, 'rf')
      if backup then
        uv.fs_rename(backup, target)
      end
      cleanup()
      return nil, save_err
    end
  end
  -- Only remove the backup after the replacement is valid and the manifest
  -- has been committed (or recording was explicitly disabled).
  if backup then
    vim.fn.delete(backup, 'rf')
  end
  cleanup()
  return result
end

--- Extract a verified VSIX/zip archive into `netbeans/<version>` and record it
--- in the manifest atomically. Caller must hold the `netbeans` lock when
--- multiple Neovim instances may install concurrently.
--- @param archive string path to the .vsix/zip
--- @param version string|nil
--- @param opts table|nil { force = boolean, record = boolean, checksum = string }
--- @return table|nil result
--- @return string|nil err
function M.install_from_archive(archive, version, opts)
  opts = opts or {}
  version = tostring(version or config.NETBEANS_VERSION)
  if not manifest.valid_version(version) then
    return nil, ('invalid NetBeans version selector %q'):format(version)
  end
  local paths = state.ensure_data_dirs()
  local target = vim.fs.joinpath(paths.netbeans, version)
  local target_launcher = vim.fs.joinpath(target, 'bin', 'nbcode')

  local existing = chmod_and_validate(target_launcher)
  if existing and not opts.force then
    local result = {
      launcher = existing.launcher,
      bundle_root = existing.root,
      path = target,
      version = version,
      checksum = opts.checksum,
      installed = false,
    }
    if opts.record ~= false then
      local ok, err = M.record_netbeans(result)
      if not ok then
        return nil, err
      end
    end
    return result
  end

  local staging = vim.fs.joinpath(
    paths.netbeans,
    ('.staging-%s-%d-%d'):format(version, uv.os_getpid(), uv.hrtime())
  )
  vim.fn.mkdir(staging, 'p')
  local ok_extract, extract_err = download.extract_zip(archive, staging, { pattern = 'extension/nbcode/*' })
  if not ok_extract then
    vim.fn.delete(staging, 'rf')
    return nil, extract_err
  end
  return M._finish_install_staging(staging, version, opts)
end

--- Make a valid managed bundle the manifest's current selection. Used after a
--- broken selected version was replaced by a valid installed/pinned bundle.
--- Returns nil + the write error if the reconciled selection cannot be
--- persisted, so callers never report success while the manifest still points
--- at the broken version.
--- @param result table|nil
--- @return table|nil result
--- @return string|nil err
function M.reconcile_managed(result)
  if type(result) ~= 'table' or type(result.launcher) ~= 'string' then
    return result
  end
  local version = result.version and tostring(result.version) or nil
  if not version or not manifest.valid_version(version) then
    return result
  end
  local valid = chmod_and_validate(result.launcher)
  if not valid then
    return result
  end
  local ok, save_err = manifest.transaction(function(data)
    local nb = data.netbeans
    local old_current = nb.current
    local existing = nb.installed[version]

    -- Preserve only a distinct, usable previous selection; never leave
    -- previous == current (which would make rollback a no-op).
    local previous
    if type(nb.previous) == 'string' and nb.previous ~= version then
      local prev_entry = nb.installed[nb.previous]
      if prev_entry and type(prev_entry.launcher) == 'string' and chmod_and_validate(prev_entry.launcher) then
        previous = nb.previous
      end
    end
    if not previous and old_current and old_current ~= version then
      local old_entry = nb.installed[old_current]
      if old_entry and type(old_entry.launcher) == 'string' and chmod_and_validate(old_entry.launcher) then
        previous = old_current
      end
    end
    if previous == version then
      previous = nil
    end
    nb.previous = previous

    nb.installed[version] = {
      version = version,
      path = type(result.path) == 'string' and result.path or valid.root,
      launcher = valid.launcher,
      bundle_root = valid.root,
      checksum = existing and existing.checksum or result.checksum,
      installed_at = existing and existing.installed_at or os.time(),
    }
    nb.current = version
    return true
  end)
  if not ok then
    return nil, save_err
  end
  result.untracked = nil
  result.source = 'managed (' .. version .. ')'
  result.bundle_root = valid.root
  result.launcher = valid.launcher
  return result
end

--- Record a NetBeans installation in the manifest, preserving rollback info.
--- @param result table
--- @return boolean|nil ok
--- @return string|nil err
function M.record_netbeans(result)
  local saved, save_err = manifest.transaction(function(data)
    local nb = data.netbeans
    local old_current = nb.current
    if old_current and old_current ~= result.version and nb.installed[old_current] then
      nb.previous = old_current
    end
    nb.installed[result.version] = {
      version = result.version,
      path = result.path,
      launcher = result.launcher,
      bundle_root = result.bundle_root,
      checksum = result.checksum,
      installed_at = result.installed_at or os.time(),
    }
    nb.current = result.version
    return true
  end)
  if not saved then
    return nil, save_err
  end
  return true
end

--- Download (or reuse a verified cached archive) and install one version.
--- @param cfg table|nil
--- @param version string
--- @param opts table|nil
--- @param label string
--- @return table|nil result
--- @return string|nil err
local function download_and_install(cfg, version, opts, label)
  local spec, spec_err = M.spec_for_version(version, cfg)
  if not spec then
    progress.finish_install_progress('NetBeans installation failed: ' .. tostring(spec_err), vim.log.levels.ERROR)
    return nil, spec_err
  end
  local paths = state.ensure_data_dirs()
  local archive = vim.fs.joinpath(paths.downloads, spec.filename)
  progress.install_progress(label .. ' Apache NetBeans ' .. version)
  local dl, dl_err = download.download(spec.url, archive, {
    algorithm = 'sha512',
    checksum = spec.sha512,
    checksum_url = spec.sha512 and nil or spec.checksum_url,
    on_progress = progress_reporter(label .. ' Apache NetBeans ' .. version),
    http_text = opts.http_text,
    transport = opts.transport,
    total_size = opts.total_size,
    no_head = opts.no_head,
    stall_timeout = opts.stall_timeout,
  })
  if not dl then
    progress.finish_install_progress('NetBeans download failed: ' .. tostring(dl_err), vim.log.levels.ERROR)
    return nil, dl_err
  end
  progress.install_progress('Installing Apache NetBeans ' .. version)
  local installed, inst_err = M.install_from_archive(archive, version, {
    checksum = dl.checksum,
    force = true,
    record = true,
  })
  if not installed then
    progress.finish_install_progress('NetBeans installation failed: ' .. tostring(inst_err), vim.log.levels.ERROR)
    return nil, inst_err
  end
  progress.finish_install_progress(
    ('Installed Apache NetBeans %s at %s'):format(version, installed.path),
    vim.log.levels.INFO
  )
  installed.source = 'managed (' .. version .. ')'
  installed.managed = true
  installed.archive = archive
  installed.cached = dl.cached == true
  return installed
end

--- Async download/install used by background setup. Invokes `cb(result, err)`
--- on the main loop.
--- @param cfg table|nil
--- @param version string
--- @param opts table
--- @param label string
--- @param cb fun(result: table|nil, err: string|nil)
function M._download_and_install_async(cfg, version, opts, label, cb)
  local finished = false
  local function complete(result, err)
    if finished then
      return
    end
    finished = true
    vim.schedule(function()
      cb(result, err)
    end)
  end
  local function show_progress(text, level)
    pcall(progress.finish_install_progress, text, level)
  end
  local function fail(prefix, err)
    local message = tostring(err)
    show_progress(prefix .. message, vim.log.levels.ERROR)
    complete(nil, message)
  end

  local ok_start, start_err = pcall(function()
    local spec, spec_err = M.spec_for_version(version, cfg)
    if not spec then
      fail('NetBeans installation failed: ', spec_err)
      return
    end
    local paths = state.ensure_data_dirs()
    local archive = vim.fs.joinpath(paths.downloads, spec.filename)
    pcall(progress.install_progress, label .. ' Apache NetBeans ' .. version)
    local ok_dl_call, dl_call_err = pcall(
      download.download_async,
      spec.url,
      archive,
      {
        algorithm = 'sha512',
        checksum = spec.sha512,
        checksum_url = spec.sha512 and nil or spec.checksum_url,
        on_progress = progress_reporter(label .. ' Apache NetBeans ' .. version),
        async_http_text = opts.async_http_text,
        async_transport = opts.async_transport,
        total_size = opts.total_size,
        no_head = opts.no_head,
        remote_size_async = opts.remote_size_async,
        stall_timeout = opts.stall_timeout,
      },
      function(dl, dl_err)
        if finished then
          return
        end
        local ok_cb, cb_err = pcall(function()
          if not dl then
            show_progress('NetBeans download failed: ' .. tostring(dl_err), vim.log.levels.ERROR)
            complete(nil, dl_err)
            return
          end
          pcall(progress.install_progress, 'Installing Apache NetBeans ' .. version)
          local staging = vim.fs.joinpath(
            paths.netbeans,
            ('.staging-%s-%d-%d'):format(version, uv.os_getpid(), uv.hrtime())
          )
          vim.fn.mkdir(staging, 'p')
          local ok_extract_call, extract_call_err = pcall(
            download.extract_zip_async,
            archive,
            staging,
            { pattern = 'extension/nbcode/*' },
            function(ok, err)
              if finished then
                return
              end
              local ok_inner, inner_err = pcall(function()
                if active_task and active_task.cancelled then
                  vim.fn.delete(staging, 'rf')
                  show_progress('NetBeans installation cancelled', vim.log.levels.WARN)
                  complete(nil, 'installation cancelled')
                  return
                end
                if not ok then
                  vim.fn.delete(staging, 'rf')
                  show_progress('NetBeans installation failed: ' .. tostring(err), vim.log.levels.ERROR)
                  complete(nil, err)
                  return
                end
                local installed, inst_err = M._finish_install_staging(staging, version, {
                  checksum = dl.checksum,
                  force = true,
                  record = true,
                })
                if not installed then
                  show_progress('NetBeans installation failed: ' .. tostring(inst_err), vim.log.levels.ERROR)
                  complete(nil, inst_err)
                  return
                end
                show_progress(
                  ('Installed Apache NetBeans %s at %s'):format(version, installed.path),
                  vim.log.levels.INFO
                )
                installed.source = 'managed (' .. version .. ')'
                installed.managed = true
                installed.archive = archive
                installed.cached = dl.cached == true
                complete(installed)
              end)
              if not ok_inner then
                pcall(vim.fn.delete, staging, 'rf')
                fail('NetBeans installation failed: ', inner_err)
              end
            end
          )
          if not ok_extract_call then
            pcall(vim.fn.delete, staging, 'rf')
            fail('NetBeans installation failed: ', extract_call_err)
          end
        end)
        if not ok_cb then
          fail('NetBeans installation failed: ', cb_err)
        end
      end
    )
    if not ok_dl_call then
      fail('NetBeans installation failed: ', dl_call_err)
    end
  end)
  if not ok_start then
    fail('NetBeans installation failed: ', start_err)
  end
end

--- @return boolean
function M.is_installing()
  return active_task ~= nil
end

--- Cancel a background installation. The partial `.part` download is preserved
--- and the installation lock is released when the cancelled task unwinds.
function M.cancel()
  if active_task then
    active_task.cancelled = true
  end
  download.cancel()
end

--- Ensure a managed NetBeans installation exists, downloading only when needed.
--- @param cfg table|nil
--- @param opts table|nil
--- @return table|nil info
--- @return string|nil err
function M.ensure_netbeans(cfg, opts)
  cfg = cfg or {}
  opts = opts or {}
  local target_version = tostring(
    opts.version or (cfg.netbeans and cfg.netbeans.version) or config.NETBEANS_VERSION
  )
  if not manifest.valid_version(target_version) then
    return nil, ('invalid NetBeans version selector %q'):format(target_version)
  end
  if not opts.force then
    local existing = M.find_managed(cfg, target_version)
    if existing and existing.version == target_version and not existing.untracked then
      existing.installed = false
      existing.cached = true
      return existing
    end
  end

  return M.with_lock('netbeans', {
    wait_timeout = opts.lock_timeout,
    on_wait = opts.on_wait or function(owner)
      progress.install_progress(
        'Waiting for another netbeans-lsp.nvim installation' .. (owner and owner.pid and (' (pid ' .. owner.pid .. ')') or '') .. '…'
      )
    end,
  }, function()
    M.recover_backups()
    if not opts.force then
      local existing = M.find_managed(cfg, target_version)
      if existing and existing.version == target_version then
        local reconciled, reconcile_err = M.reconcile_managed(existing)
        if not reconciled then
          return nil, reconcile_err
        end
        reconciled.installed = false
        reconciled.cached = true
        return reconciled
      end
    end
    return download_and_install(cfg, target_version, opts, 'Downloading')
  end)
end

--- Background variant of ensure_netbeans. Never blocks the editor; callbacks
--- run on the main loop. `opts.async_transport` can be injected for tests.
--- @param cfg table|nil
--- @param opts table|nil
--- @param cb fun(result: table|nil, err: string|nil)
function M.ensure_netbeans_async(cfg, opts, cb)
  cfg = cfg or {}
  opts = opts or {}
  local target_version = tostring(
    opts.version or (cfg.netbeans and cfg.netbeans.version) or config.NETBEANS_VERSION
  )
  local task
  local completed = false
  local function complete(result, err)
    if completed then
      return
    end
    completed = true
    if task and task.lock then
      M.release_lock(task.lock)
      task.lock = nil
    end
    if task and active_task == task then
      active_task = nil
    end
    vim.schedule(function()
      cb(result, err)
    end)
  end
  if not manifest.valid_version(target_version) then
    complete(nil, ('invalid NetBeans version selector %q'):format(target_version))
    return
  end
  if active_task then
    complete(nil, 'another netbeans-lsp.nvim installation is already in progress')
    return
  end
  if not opts.force then
    local existing = M.find_managed(cfg, target_version)
    if existing and existing.version == target_version and not existing.untracked then
      existing.installed = false
      existing.cached = true
      complete(existing)
      return
    end
  end
  task = { cancelled = false }
  active_task = task
  local ok_acquire, acquire_err = pcall(M.acquire_lock_async, 'netbeans', {
    wait_timeout = opts.lock_timeout,
    is_cancelled = function()
      return task.cancelled
    end,
    on_wait = opts.on_wait or function(owner)
      progress.install_progress(
        'Waiting for another netbeans-lsp.nvim installation' .. (owner and owner.pid and (' (pid ' .. owner.pid .. ')') or '') .. '…'
      )
    end,
  }, function(lock, lock_err)
    if not lock then
      complete(nil, lock_err or 'could not acquire installation lock')
      return
    end
    task.lock = lock
    if task.cancelled then
      complete(nil, 'installation cancelled')
      return
    end
    local ok_cb, cb_err = pcall(function()
      M.recover_backups()
      if not opts.force then
        local existing = M.find_managed(cfg, target_version)
        if existing and existing.version == target_version then
          local reconciled, reconcile_err = M.reconcile_managed(existing)
          if not reconciled then
            complete(nil, reconcile_err)
            return
          end
          reconciled.installed = false
          reconciled.cached = true
          complete(reconciled)
          return
        end
      end
      M._download_and_install_async(cfg, target_version, opts, 'Downloading', function(result, err)
        if task.cancelled and not result then
          err = 'installation cancelled'
        end
        complete(result, err)
      end)
    end)
    if not ok_cb then
      pcall(
        progress.finish_install_progress,
        'NetBeans installation failed: ' .. tostring(cb_err),
        vim.log.levels.ERROR
      )
      complete(nil, tostring(cb_err))
    end
  end)
  if not ok_acquire then
    pcall(
      progress.finish_install_progress,
      'NetBeans installation failed: ' .. tostring(acquire_err),
      vim.log.levels.ERROR
    )
    complete(nil, tostring(acquire_err))
  end
end

--- Explicitly install or update a NetBeans version, keeping the previous
--- installation available for rollback.
--- @param cfg table|nil
--- @param opts table|nil { version = string, force = boolean }
--- @return table|nil result
--- @return string|nil err
function M.update(cfg, opts)
  cfg = cfg or {}
  opts = opts or {}
  local version = tostring(
    opts.version or (cfg.netbeans and cfg.netbeans.version) or config.NETBEANS_VERSION
  )
  if not manifest.valid_version(version) then
    progress.finish_install_progress(
      ('NetBeans installation failed: invalid NetBeans version selector %q'):format(version),
      vim.log.levels.ERROR
    )
    return nil, ('invalid NetBeans version selector %q'):format(version)
  end
  return M.with_lock('netbeans', {
    wait_timeout = opts.lock_timeout,
    on_wait = opts.on_wait,
  }, function()
    M.recover_backups()
    local data = manifest.load()
    local current_entry, current = manifest.current_netbeans(data)
    if current == version and not opts.force then
      local valid = current_entry and chmod_and_validate(current_entry.launcher)
      if valid then
        progress.finish_install_progress(
          ('Apache NetBeans %s is already installed at %s'):format(version, valid.root)
        )
        return {
          launcher = valid.launcher,
          bundle_root = valid.root,
          path = current_entry.path,
          version = version,
          source = 'managed (' .. version .. ')',
          managed = true,
          up_to_date = true,
          installed = false,
        }
      end
    end
    local result, err = download_and_install(cfg, version, opts, 'Installing')
    if result then
      result.updated = current ~= version
      result.previous = current ~= version and current or nil
    end
    return result, err
  end)
end

--- Roll back to the previously selected managed NetBeans version.
--- @param cfg table|nil
--- @param opts table|nil
--- @return table|nil result
--- @return string|nil err
function M.rollback(cfg, opts)
  opts = opts or {}
  return M.with_lock('netbeans', {
    wait_timeout = opts.lock_timeout,
    on_wait = opts.on_wait,
  }, function()
    return manifest.transaction(function(data)
      local previous = data.netbeans.previous
      if not previous or not data.netbeans.installed[previous] then
        return nil, 'no previous NetBeans installation is available to roll back to'
      end
      local entry = data.netbeans.installed[previous]
      local valid = chmod_and_validate(entry.launcher)
      if not valid then
        return nil, ('previous NetBeans installation %s is not usable: %s'):format(
          tostring(previous),
          tostring(entry.launcher)
        )
      end
      local old_current = data.netbeans.current
      data.netbeans.current = previous
      if old_current and old_current ~= previous and data.netbeans.installed[old_current] then
        data.netbeans.previous = old_current
      else
        data.netbeans.previous = nil
      end
      return {
        launcher = valid.launcher,
        bundle_root = valid.root,
        path = entry.path,
        version = previous,
        source = 'managed (' .. previous .. ')',
        managed = true,
        rolled_back = true,
        previous = data.netbeans.previous,
      }
    end)
  end)
end

--- Remove leftover `.staging-*` extraction directories under netbeans/.
--- Backups (`.old-*`) are left untouched and handled by recover_backups(),
--- because they may still hold the last usable installation.
--- @return integer removed
function M.cleanup_staging()
  local paths = state.data_paths()
  local handle = uv.fs_scandir(paths.netbeans)
  if not handle then
    return 0
  end
  local removed = 0
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:match('^%.staging%-') then
      vim.fn.delete(vim.fs.joinpath(paths.netbeans, name), 'rf')
      removed = removed + 1
    end
  end
  return removed
end

--- Recover or clean `.old-*` backups left by an interrupted install.
--- A valid backup replaces a missing/broken target and is recorded in the
--- manifest; when the target is already valid the backup is redundant.
--- @return string[] recovered_versions
function M.recover_backups()
  local paths = state.ensure_data_dirs()
  local handle = uv.fs_scandir(paths.netbeans)
  if not handle then
    return {}
  end
  local backups = {}
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    local base = name:match('^(.+)%.old%-')
    if base and manifest.valid_version(base) then
      backups[#backups + 1] = {
        version = base,
        path = vim.fs.joinpath(paths.netbeans, name),
      }
    end
  end
  local recovered = {}
  for _, backup in ipairs(backups) do
    local target = vim.fs.joinpath(paths.netbeans, backup.version)
    local target_launcher = vim.fs.joinpath(target, 'bin', 'nbcode')
    local backup_launcher = vim.fs.joinpath(backup.path, 'bin', 'nbcode')
    local target_valid = chmod_and_validate(target_launcher)
    local backup_valid = chmod_and_validate(backup_launcher)
    if not target_valid and backup_valid then
      if vim.fn.isdirectory(target) == 1 or vim.fn.filereadable(target) == 1 then
        vim.fn.delete(target, 'rf')
      end
      local moved = uv.fs_rename(backup.path, target)
      if moved then
        recovered[#recovered + 1] = backup.version
        manifest.transaction(function(data)
          local nb = data.netbeans
          local existing = nb.installed[backup.version]
          nb.installed[backup.version] = {
            version = backup.version,
            path = target,
            launcher = target_launcher,
            bundle_root = target,
            checksum = existing and existing.checksum or nil,
            installed_at = existing and existing.installed_at or os.time(),
          }
          if nb.current == nil or nb.current == backup.version then
            nb.current = backup.version
          end
          return true
        end)
      end
    elseif target_valid then
      -- The target is usable; any backup (valid or broken) is redundant.
      vim.fn.delete(backup.path, 'rf')
    else
      vim.fn.delete(backup.path, 'rf')
    end
  end
  return recovered
end

--- Repair a broken managed installation, reusing the verified cached archive
--- when possible and restoring valid `.old-*` backups first.
--- @param cfg table|nil
--- @param opts table|nil { version = string, force = boolean }
--- @return table|nil result
--- @return string|nil err
function M.repair(cfg, opts)
  cfg = cfg or {}
  opts = opts or {}
  if opts.version ~= nil and not manifest.valid_version(tostring(opts.version)) then
    return nil, ('invalid NetBeans version selector %q'):format(tostring(opts.version))
  end
  return M.with_lock('netbeans', {
    wait_timeout = opts.lock_timeout,
    on_wait = opts.on_wait,
  }, function()
    M.cleanup_staging()
    local recovered = M.recover_backups()
    local recovered_set = {}
    for _, version in ipairs(recovered) do
      recovered_set[version] = true
    end
    local data = manifest.load()
    local entry, current = manifest.current_netbeans(data)
    local version = tostring(
      opts.version or current or (cfg.netbeans and cfg.netbeans.version) or config.NETBEANS_VERSION
    )
    if not manifest.valid_version(version) then
      return nil, ('invalid NetBeans version selector %q'):format(version)
    end
    local was_recovered = recovered_set[version] == true
    local target_dir = vim.fs.joinpath(state.data_paths().netbeans, version)
    local target_launcher = vim.fs.joinpath(target_dir, 'bin', 'nbcode')
    if not opts.force and current == version and entry then
      local valid = chmod_and_validate(entry.launcher)
      if valid then
        return {
          launcher = valid.launcher,
          bundle_root = valid.root,
          path = entry.path,
          version = version,
          source = 'managed (' .. version .. ')',
          managed = true,
          healthy = not was_recovered,
          repaired = was_recovered,
          recovered_backups = recovered,
        }
      end
    elseif not opts.force then
      local valid = chmod_and_validate(target_launcher)
      if valid then
        local result = {
          launcher = valid.launcher,
          bundle_root = valid.root,
          path = target_dir,
          version = version,
          source = 'managed (' .. version .. ')',
          managed = true,
          healthy = not was_recovered,
          repaired = was_recovered,
          recovered_backups = recovered,
        }
        local ok, save_err = M.record_netbeans(result)
        if not ok then
          return nil, save_err
        end
        return result
      end
    end

    local spec, spec_err = M.spec_for_version(version, cfg)
    if not spec then
      return nil, spec_err
    end
    local archive = vim.fs.joinpath(state.data_paths().downloads, spec.filename)
    if vim.fn.filereadable(archive) == 1 then
      local checksum = spec.sha512
      if not checksum then
        local text, fetch_err = (opts.http_text or download.http_text)(spec.checksum_url, opts)
        if not text then
          return nil, fetch_err
        end
        checksum = text
      end
      local parsed = download.parse_checksum_output(checksum, 'sha512')
      local verified = parsed and download.verify_checksum(archive, 'sha512', parsed)
      if verified == true then
        progress.install_progress('Reinstalling Apache NetBeans ' .. version .. ' from cached archive')
        local installed, install_err = M.install_from_archive(archive, version, {
          force = true,
          record = true,
          checksum = parsed,
        })
        if not installed then
          progress.finish_install_progress('NetBeans repair failed: ' .. tostring(install_err), vim.log.levels.ERROR)
          return nil, install_err
        end
        progress.finish_install_progress(
          ('Repaired Apache NetBeans %s at %s'):format(version, installed.path),
          vim.log.levels.INFO
        )
        installed.source = 'managed (' .. version .. ')'
        installed.managed = true
        installed.repaired = true
        installed.recovered_backups = recovered
        return installed
      end
    end
    local result, err = download_and_install(cfg, version, opts, 'Repairing')
    if result then
      result.repaired = true
      result.recovered_backups = recovered
    end
    return result, err
  end)
end

-- Managed JDK installation ----------------------------------------------------

--- @param major any
--- @return string|nil key
--- @return integer|nil number
local function valid_jdk_major(major)
  local num = tonumber(major)
  if not num or num < 8 or num > 99 or math.floor(num) ~= num then
    return nil
  end
  return tostring(num), num
end

--- @param home string|nil
--- @param expected_major integer|nil
--- @return table|nil valid { home, info, major }
--- @return string|nil err
local function validate_jdk_home(home, expected_major)
  local resolved, err = jdk.resolve_home(home)
  if not resolved then
    return nil, err or ('not a JDK home: ' .. tostring(home))
  end
  local info = jdk.info(resolved)
  local major = jdk.major_version(info)
  if expected_major and major ~= tonumber(expected_major) then
    return nil, ('JDK at %s is Java %s, expected Java %s'):format(
      resolved,
      tostring(major),
      tostring(expected_major)
    )
  end
  return { home = resolved, info = info, major = major }
end

--- @param staging string
--- @return string|nil home
local function find_extracted_jdk_home(staging)
  local function visit(dir, depth)
    if depth > 4 then
      return nil
    end
    local home = jdk.resolve_home(dir)
    if home then
      return home
    end
    local handle = uv.fs_scandir(dir)
    if not handle then
      return nil
    end
    while true do
      local name = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if not name:match('^%.') then
        local path = vim.fs.joinpath(dir, name)
        local st = uv.fs_stat(path)
        if st and st.type == 'directory' then
          local found = visit(path, depth + 1)
          if found then
            return found
          end
        end
      end
    end
    return nil
  end
  return visit(staging, 0)
end

--- Find a valid managed JDK for a major version without downloading.
--- @param major integer|string
--- @param cfg table|nil
--- @return table|nil info
function M.find_managed_jdk(major, cfg)
  local _ = cfg
  local key, major_num = valid_jdk_major(major)
  if not key then
    return nil
  end
  local paths = state.data_paths()
  local data = manifest.load()
  local entry = data.jdks[key]
  if type(entry) == 'table' and type(entry.home) == 'string' then
    local valid = validate_jdk_home(entry.home, major_num)
    if valid then
      return {
        home = valid.home,
        info = valid.info,
        major = major_num,
        version = valid.info.version,
        vendor = valid.info.vendor,
        source = 'managed (' .. key .. ')',
        managed = true,
        installed = false,
        path = type(entry.path) == 'string' and entry.path or valid.home,
      }
    end
  end
  local target = vim.fs.joinpath(paths.jdks, key)
  local valid = validate_jdk_home(target, major_num)
  if valid then
    return {
      home = valid.home,
      info = valid.info,
      major = major_num,
      version = valid.info.version,
      vendor = valid.info.vendor,
      source = 'managed (' .. key .. ')',
      managed = true,
      installed = false,
      path = target,
      untracked = true,
    }
  end
  return nil
end

--- @param result table
--- @return boolean|nil ok
--- @return string|nil err
local function record_jdk(result)
  local key = valid_jdk_major(result.major)
  if not key then
    return nil, ('invalid JDK major version %q'):format(tostring(result.major))
  end
  local saved, save_err = manifest.transaction(function(data)
    data.jdks[key] = {
      major = result.major,
      home = result.home,
      path = result.path or result.home,
      version = result.version,
      vendor = result.vendor,
      checksum = result.checksum,
      installed_at = result.installed_at or os.time(),
    }
    return true
  end)
  if not saved then
    return nil, save_err
  end
  return true
end

--- Record a validated managed JDK as the manifest entry for its major version.
--- @param result table|nil
--- @return table|nil result
--- @return string|nil err
function M.reconcile_jdk(result)
  if type(result) ~= 'table' or type(result.home) ~= 'string' then
    return result
  end
  local key, major_num = valid_jdk_major(result.major)
  if not key then
    return result
  end
  local valid = validate_jdk_home(result.home, major_num)
  if not valid then
    return result
  end
  local ok, save_err = record_jdk({
    major = major_num,
    home = valid.home,
    path = result.path or valid.home,
    version = valid.info.version,
    vendor = valid.info.vendor,
    checksum = result.checksum,
  })
  if not ok then
    return nil, save_err
  end
  result.untracked = nil
  result.home = valid.home
  result.info = valid.info
  result.version = valid.info.version
  result.vendor = valid.info.vendor
  result.major = major_num
  result.source = 'managed (' .. key .. ')'
  result.managed = true
  return result
end

--- Cleanup leftover JDK staging and recover .old-* backups. When `major_filter`
--- is given, only that major's staging/backups are touched (the caller holds
--- that major's installation lock).
--- @param major_filter integer|string|nil
--- @return string[] recovered_majors
function M.recover_jdk_backups(major_filter)
  local filter_key
  if major_filter ~= nil then
    local key = valid_jdk_major(major_filter)
    if not key then
      return {}
    end
    filter_key = key
  end
  local paths = state.ensure_data_dirs()
  local handle = uv.fs_scandir(paths.jdks)
  if not handle then
    return {}
  end
  local entries = {}
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    entries[#entries + 1] = name
  end
  local recovered = {}
  for _, name in ipairs(entries) do
    local staging_major = name:match('^%.staging%-(%d+)%-')
    if
      name:match('^%.staging%-')
      and (filter_key == nil or staging_major == filter_key)
    then
      vim.fn.delete(vim.fs.joinpath(paths.jdks, name), 'rf')
    end
  end
  for _, name in ipairs(entries) do
    local base = name:match('^(.+)%.old%-')
    if base and valid_jdk_major(base) and (filter_key == nil or base == filter_key) then
      local target = vim.fs.joinpath(paths.jdks, base)
      local backup_path = vim.fs.joinpath(paths.jdks, name)
      local target_valid = validate_jdk_home(target, tonumber(base))
      local backup_valid = validate_jdk_home(backup_path, tonumber(base))
      if not target_valid and backup_valid then
        if vim.fn.isdirectory(target) == 1 or vim.fn.filereadable(target) == 1 then
          vim.fn.delete(target, 'rf')
        end
        if uv.fs_rename(backup_path, target) then
          recovered[#recovered + 1] = base
          record_jdk({
            major = tonumber(base),
            home = target,
            path = target,
            version = backup_valid.info.version,
            vendor = backup_valid.info.vendor,
          })
        end
      elseif target_valid or not backup_valid then
        vim.fn.delete(backup_path, 'rf')
      end
    end
  end
  return recovered
end

--- Finalize an extracted JDK staging directory atomically, keeping the old
--- target as a backup until validation and manifest commit succeed.
--- @param staging string
--- @param major integer|string
--- @param opts table|nil
--- @return table|nil result
--- @return string|nil err
function M._finish_jdk_staging(staging, major, opts)
  opts = opts or {}
  local key, major_num = valid_jdk_major(major)
  local function cleanup()
    vim.fn.delete(staging, 'rf')
  end
  if not key then
    cleanup()
    return nil, ('invalid JDK major version %q'):format(tostring(major))
  end
  local paths = state.ensure_data_dirs()
  local target = vim.fs.joinpath(paths.jdks, key)
  local home = find_extracted_jdk_home(staging)
  if not home then
    cleanup()
    return nil, 'archive does not contain a JDK home (missing bin/java)'
  end
  local valid = validate_jdk_home(home, major_num)
  if not valid then
    cleanup()
    return nil, ('extracted JDK is not Java %s: %s'):format(key, tostring(home))
  end
  local backup
  if vim.fn.isdirectory(target) == 1 or vim.fn.filereadable(target) == 1 then
    backup = target .. '.old-' .. tostring(uv.os_getpid()) .. '-' .. tostring(uv.hrtime())
    local moved, move_err = uv.fs_rename(target, backup)
    if not moved then
      cleanup()
      return nil, 'could not move existing JDK aside: ' .. tostring(move_err)
    end
  end
  local ok_move, move_err = uv.fs_rename(home, target)
  if not ok_move then
    if backup then
      uv.fs_rename(backup, target)
    end
    cleanup()
    return nil, 'could not move extracted JDK into place: ' .. tostring(move_err)
  end
  local installed = validate_jdk_home(target, major_num)
  if not installed then
    vim.fn.delete(target, 'rf')
    if backup then
      uv.fs_rename(backup, target)
    end
    cleanup()
    return nil, 'installed JDK failed validation'
  end
  local result = {
    home = target,
    path = target,
    info = installed.info,
    major = major_num,
    version = installed.info.version,
    vendor = installed.info.vendor,
    checksum = opts.checksum,
    installed_at = os.time(),
    installed = true,
    source = 'managed (' .. key .. ')',
    managed = true,
  }
  if opts.record ~= false then
    local ok, save_err = record_jdk(result)
    if not ok then
      vim.fn.delete(target, 'rf')
      if backup then
        uv.fs_rename(backup, target)
      end
      cleanup()
      return nil, save_err
    end
  end
  if backup then
    vim.fn.delete(backup, 'rf')
  end
  cleanup()
  return result
end

--- Extract and install a JDK tar.gz archive into jdks/<major>.
--- @param archive string
--- @param major integer|string
--- @param opts table|nil
--- @return table|nil result
--- @return string|nil err
function M.install_jdk_from_archive(archive, major, opts)
  opts = opts or {}
  local key, major_num = valid_jdk_major(major)
  if not key then
    return nil, ('invalid JDK major version %q'):format(tostring(major))
  end
  local paths = state.ensure_data_dirs()
  if not opts.force then
    local existing = M.find_managed_jdk(major_num)
    if existing then
      if existing.untracked then
        local reconciled, err = M.reconcile_jdk(existing)
        if not reconciled then
          return nil, err
        end
        existing = reconciled
      end
      existing.cached = true
      existing.installed = false
      return existing
    end
  end
  local staging = vim.fs.joinpath(
    paths.jdks,
    ('.staging-%s-%d-%d'):format(key, uv.os_getpid(), uv.hrtime())
  )
  vim.fn.mkdir(staging, 'p')
  local ok, err = download.extract_tar_gz(archive, staging)
  if not ok then
    vim.fn.delete(staging, 'rf')
    return nil, err
  end
  return M._finish_jdk_staging(staging, major_num, opts)
end

--- Ensure a managed JDK for `opts.major` exists (downloads Temurin if needed).
--- @param cfg table|nil
--- @param opts table|nil { major, force, http_text, transport, platform }
--- @return table|nil result
--- @return string|nil err
function M.ensure_jdk(cfg, opts)
  cfg = cfg or {}
  opts = opts or {}
  local major_requested = opts.major or (type(cfg.jdk) == 'table' and cfg.jdk.server_major) or 21
  local key, major_num = valid_jdk_major(major_requested)
  if not key then
    return nil, ('invalid JDK major version %q'):format(tostring(major_requested))
  end
  if not opts.force then
    local existing = M.find_managed_jdk(major_num, cfg)
    if existing and not existing.untracked then
      existing.cached = true
      existing.installed = false
      return existing
    end
  end
  return M.with_lock('jdk-' .. key, {
    wait_timeout = opts.lock_timeout,
    on_wait = opts.on_wait or function(owner)
      progress.install_progress(
        'Waiting for another netbeans-lsp.nvim JDK installation'
          .. (owner and owner.pid and (' (pid ' .. owner.pid .. ')') or '')
          .. '…'
      )
    end,
  }, function()
    M.recover_jdk_backups(key)
    if not opts.force then
      local existing = M.find_managed_jdk(major_num, cfg)
      if existing then
        local reconciled, reconcile_err = M.reconcile_jdk(existing)
        if not reconciled then
          return nil, reconcile_err
        end
        reconciled.cached = true
        reconciled.installed = false
        return reconciled
      end
    end
    local jdk_cfg = type(cfg.jdk) == 'table' and cfg.jdk or {}
    local spec, lookup_err = jdk.lookup_temurin(major_num, {
      platform = opts.platform,
      vendor = opts.vendor or jdk_cfg.vendor,
      image_type = opts.image_type or jdk_cfg.image_type,
      http_text = opts.http_text,
      timeout = opts.timeout,
    })
    if not spec then
      progress.finish_install_progress('JDK download failed: ' .. tostring(lookup_err), vim.log.levels.ERROR)
      return nil, lookup_err
    end
    local paths = state.ensure_data_dirs()
    local archive = vim.fs.joinpath(paths.downloads, spec.filename)
    progress.install_progress('Downloading Temurin JDK ' .. key)
    local dl, dl_err = download.download(spec.url, archive, {
      algorithm = 'sha256',
      checksum = spec.sha256,
      on_progress = progress_reporter('Downloading Temurin JDK ' .. key),
      http_text = opts.http_text,
      transport = opts.transport,
      total_size = opts.total_size,
      no_head = opts.no_head,
      stall_timeout = opts.stall_timeout,
    })
    if not dl then
      progress.finish_install_progress('JDK download failed: ' .. tostring(dl_err), vim.log.levels.ERROR)
      return nil, dl_err
    end
    progress.install_progress('Installing Temurin JDK ' .. key)
    local installed, inst_err = M.install_jdk_from_archive(archive, major_num, {
      checksum = dl.checksum,
      force = true,
      record = true,
    })
    if not installed then
      progress.finish_install_progress('JDK installation failed: ' .. tostring(inst_err), vim.log.levels.ERROR)
      return nil, inst_err
    end
    progress.finish_install_progress(
      ('Installed Temurin JDK %s at %s'):format(key, installed.home),
      vim.log.levels.INFO
    )
    installed.cached = dl.cached == true
    return installed
  end)
end

--- @param cfg table|nil
--- @param major_num integer
--- @param key string
--- @param opts table
--- @param label string
--- @param cb fun(result: table|nil, err: string|nil)
function M._download_and_install_jdk_async(cfg, major_num, key, opts, label, cb)
  local finished = false
  local function complete(result, err)
    if finished then
      return
    end
    finished = true
    vim.schedule(function()
      cb(result, err)
    end)
  end
  local function show(text, level)
    pcall(progress.finish_install_progress, text, level)
  end
  local function fail(prefix, err)
    local message = tostring(err)
    show(prefix .. message, vim.log.levels.ERROR)
    complete(nil, message)
  end
  local ok_start, start_err = pcall(function()
    local jdk_cfg = type(cfg.jdk) == 'table' and cfg.jdk or {}
    jdk.lookup_temurin_async(major_num, {
      platform = opts.platform,
      vendor = opts.vendor or jdk_cfg.vendor,
      image_type = opts.image_type or jdk_cfg.image_type,
      async_http_text = opts.async_http_text,
      timeout = opts.timeout,
    }, function(spec, lookup_err)
      if finished then
        return
      end
      local ok_spec, cb_err = pcall(function()
        if not spec then
          fail('JDK download failed: ', lookup_err)
          return
        end
        if active_task and active_task.cancelled then
          complete(nil, 'installation cancelled')
          return
        end
        local paths = state.ensure_data_dirs()
        local archive = vim.fs.joinpath(paths.downloads, spec.filename)
        pcall(progress.install_progress, label .. ' Temurin JDK ' .. key)
        local ok_dl_call, dl_call_err = pcall(
          download.download_async,
          spec.url,
          archive,
          {
            algorithm = 'sha256',
            checksum = spec.sha256,
            on_progress = progress_reporter(label .. ' Temurin JDK ' .. key),
            async_http_text = opts.async_http_text,
            async_transport = opts.async_transport,
            total_size = opts.total_size,
            no_head = opts.no_head,
            remote_size_async = opts.remote_size_async,
            stall_timeout = opts.stall_timeout,
          },
          function(dl, dl_err)
            if finished then
              return
            end
            local ok_dl, dl_cb_err = pcall(function()
              if not dl then
                show('JDK download failed: ' .. tostring(dl_err), vim.log.levels.ERROR)
                complete(nil, dl_err)
                return
              end
              pcall(progress.install_progress, 'Installing Temurin JDK ' .. key)
              local staging = vim.fs.joinpath(
                paths.jdks,
                ('.staging-%s-%d-%d'):format(key, uv.os_getpid(), uv.hrtime())
              )
              vim.fn.mkdir(staging, 'p')
              local ok_extract_call, extract_call_err = pcall(
                download.extract_tar_gz_async,
                archive,
                staging,
                function(ok, err)
                  if finished then
                    return
                  end
                  local ok_inner, inner_err = pcall(function()
                    if active_task and active_task.cancelled then
                      vim.fn.delete(staging, 'rf')
                      show('Temurin JDK installation cancelled', vim.log.levels.WARN)
                      complete(nil, 'installation cancelled')
                      return
                    end
                    if not ok then
                      vim.fn.delete(staging, 'rf')
                      show('JDK installation failed: ' .. tostring(err), vim.log.levels.ERROR)
                      complete(nil, err)
                      return
                    end
                    local installed, inst_err = M._finish_jdk_staging(staging, major_num, {
                      checksum = dl.checksum,
                      force = true,
                      record = true,
                    })
                    if not installed then
                      show('JDK installation failed: ' .. tostring(inst_err), vim.log.levels.ERROR)
                      complete(nil, inst_err)
                      return
                    end
                    show(
                      ('Installed Temurin JDK %s at %s'):format(key, installed.home),
                      vim.log.levels.INFO
                    )
                    installed.cached = dl.cached == true
                    complete(installed)
                  end)
                  if not ok_inner then
                    pcall(vim.fn.delete, staging, 'rf')
                    fail('JDK installation failed: ', inner_err)
                  end
                end
              )
              if not ok_extract_call then
                pcall(vim.fn.delete, staging, 'rf')
                fail('JDK installation failed: ', extract_call_err)
              end
            end)
            if not ok_dl then
              fail('JDK installation failed: ', dl_cb_err)
            end
          end
        )
        if not ok_dl_call then
          fail('JDK installation failed: ', dl_call_err)
        end
      end)
      if not ok_spec then
        fail('JDK installation failed: ', cb_err)
      end
    end)
  end)
  if not ok_start then
    fail('JDK installation failed: ', start_err)
  end
end

--- Background variant of ensure_jdk.
--- @param cfg table|nil
--- @param opts table|nil
--- @param cb fun(result: table|nil, err: string|nil)
function M.ensure_jdk_async(cfg, opts, cb)
  cfg = cfg or {}
  opts = opts or {}
  local major_requested = opts.major or (type(cfg.jdk) == 'table' and cfg.jdk.server_major) or 21
  local key, major_num = valid_jdk_major(major_requested)
  local task
  local completed = false
  local function complete(result, err)
    if completed then
      return
    end
    completed = true
    if task and task.lock then
      M.release_lock(task.lock)
      task.lock = nil
    end
    if task and active_task == task then
      active_task = nil
    end
    vim.schedule(function()
      cb(result, err)
    end)
  end
  if not key then
    complete(nil, ('invalid JDK major version %q'):format(tostring(major_requested)))
    return
  end
  if active_task then
    complete(nil, 'another netbeans-lsp.nvim installation is already in progress')
    return
  end
  if not opts.force then
    local existing = M.find_managed_jdk(major_num, cfg)
    if existing and not existing.untracked then
      existing.cached = true
      existing.installed = false
      complete(existing)
      return
    end
  end
  task = { cancelled = false }
  active_task = task
  local ok_acquire, acquire_err = pcall(M.acquire_lock_async, 'jdk-' .. key, {
    wait_timeout = opts.lock_timeout,
    is_cancelled = function()
      return task.cancelled
    end,
    on_wait = opts.on_wait or function(owner)
      progress.install_progress(
        'Waiting for another netbeans-lsp.nvim JDK installation'
          .. (owner and owner.pid and (' (pid ' .. owner.pid .. ')') or '')
          .. '…'
      )
    end,
  }, function(lock, lock_err)
    if not lock then
      complete(nil, lock_err or 'could not acquire JDK installation lock')
      return
    end
    task.lock = lock
    if task.cancelled then
      complete(nil, 'installation cancelled')
      return
    end
    local ok_cb, cb_err = pcall(function()
      M.recover_jdk_backups(key)
      if not opts.force then
        local existing = M.find_managed_jdk(major_num, cfg)
        if existing then
          local reconciled, reconcile_err = M.reconcile_jdk(existing)
          if not reconciled then
            complete(nil, reconcile_err)
            return
          end
          reconciled.cached = true
          reconciled.installed = false
          complete(reconciled)
          return
        end
      end
      M._download_and_install_jdk_async(cfg, major_num, key, opts, 'Downloading', function(result, err)
        if task.cancelled and not result then
          err = 'installation cancelled'
        end
        complete(result, err)
      end)
    end)
    if not ok_cb then
      pcall(
        progress.finish_install_progress,
        'JDK installation failed: ' .. tostring(cb_err),
        vim.log.levels.ERROR
      )
      complete(nil, tostring(cb_err))
    end
  end)
  if not ok_acquire then
    pcall(
      progress.finish_install_progress,
      'JDK installation failed: ' .. tostring(acquire_err),
      vim.log.levels.ERROR
    )
    complete(nil, tostring(acquire_err))
  end
end

--- Ensure the server runtime JDK exists, downloading Temurin if needed.
--- @param cfg table|nil
--- @param opts table|nil
--- @return table|nil result
--- @return string|nil err
function M.ensure_server_jdk(cfg, opts)
  cfg = cfg or {}
  opts = opts or {}
  local resolution = jdk.resolve_server(cfg, opts)
  if resolution.error then
    return nil, resolution.error
  end
  if resolution.home then
    return {
      home = resolution.home,
      info = resolution.info,
      major = resolution.major,
      version = resolution.info and resolution.info.version,
      vendor = resolution.info and resolution.info.vendor,
      source = resolution.source,
      managed = resolution.managed,
      cached = true,
      installed = false,
    }
  end
  local major = opts.major or (type(cfg.jdk) == 'table' and cfg.jdk.server_major) or resolution.min_major or 21
  local result, err = M.ensure_jdk(cfg, vim.tbl_extend('force', opts, { major = major }))
  if result then
    result.source = result.source or ('managed (' .. tostring(result.major) .. ')')
    result.managed = true
  end
  return result, err
end

--- Async variant of ensure_server_jdk.
--- @param cfg table|nil
--- @param opts table|nil
--- @param cb fun(result: table|nil, err: string|nil)
function M.ensure_server_jdk_async(cfg, opts, cb)
  cfg = cfg or {}
  opts = opts or {}
  local resolution = jdk.resolve_server(cfg, opts)
  if resolution.error then
    vim.schedule(function()
      cb(nil, resolution.error)
    end)
    return
  end
  if resolution.home then
    vim.schedule(function()
      cb({
        home = resolution.home,
        info = resolution.info,
        major = resolution.major,
        version = resolution.info and resolution.info.version,
        vendor = resolution.info and resolution.info.vendor,
        source = resolution.source,
        managed = resolution.managed,
        cached = true,
        installed = false,
      })
    end)
    return
  end
  local jdk_cfg = type(cfg.jdk) == 'table' and cfg.jdk or {}
  if (cfg.auto_install == false or jdk_cfg.auto_install == false) and opts.force ~= true then
    vim.schedule(function()
      cb(
        nil,
        ('no compatible server JDK (Java %d+) found; run :NbInstall or set jdk_home'):format(
          resolution.min_major or 21
        )
      )
    end)
    return
  end
  local major = opts.major or jdk_cfg.server_major or resolution.min_major or 21
  M.ensure_jdk_async(cfg, vim.tbl_extend('force', opts, { major = major }), function(result, err)
    if result then
      result.source = result.source or ('managed (' .. tostring(result.major) .. ')')
      result.managed = true
    end
    cb(result, err)
  end)
end

--- Install all missing managed components (NetBeans and server JDK).
--- @param cfg table|nil
--- @param opts table|nil
--- @return table|nil result
--- @return string|nil err
function M.install_missing(cfg, opts)
  local netbeans, err = M.ensure_netbeans(cfg, opts)
  if not netbeans then
    return nil, err
  end
  local server_jdk, jdk_err = M.ensure_server_jdk(cfg, opts)
  if not server_jdk then
    return nil, jdk_err
  end
  return { netbeans = netbeans, jdk = server_jdk }
end

--- Serializable installation status for `:NbStatus` and health checks.
--- @param cfg table|nil
--- @return table
function M.status(cfg)
  cfg = cfg or {}
  local paths = state.data_paths()
  local data, load_err = manifest.load()
  local entry, current = manifest.current_netbeans(data)
  local result = {
    data_dir = paths.root,
    manifest_path = paths.manifest,
    manifest_error = load_err,
    current = current,
    previous = data.netbeans.previous,
    installed = {},
    configured_version = (cfg.netbeans and cfg.netbeans.version) or config.NETBEANS_VERSION,
    netbeans_dir = paths.netbeans,
    downloads_dir = paths.downloads,
  }
  for version, info in pairs(data.netbeans.installed or {}) do
    local valid = chmod_and_validate(info.launcher)
    result.installed[#result.installed + 1] = {
      version = version,
      launcher = info.launcher,
      path = info.path or info.bundle_root,
      installed_at = info.installed_at,
      valid = valid ~= nil,
    }
  end
  table.sort(result.installed, function(a, b)
    return a.version < b.version
  end)
  if entry then
    local valid = chmod_and_validate(entry.launcher)
    result.current_valid = valid ~= nil
    result.launcher = entry.launcher
    result.bundle_root = entry.bundle_root
  end
  result.jdks = {}
  for major, info in pairs(data.jdks or {}) do
    local major_num = tonumber(major)
    local valid = type(info) == 'table' and validate_jdk_home(info.home, major_num) or nil
    result.jdks[#result.jdks + 1] = {
      major = major_num,
      home = info.home,
      version = info.version,
      vendor = info.vendor,
      installed_at = info.installed_at,
      valid = valid ~= nil,
    }
  end
  table.sort(result.jdks, function(a, b)
    return (a.major or 0) < (b.major or 0)
  end)
  return result
end

return M
