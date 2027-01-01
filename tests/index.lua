--- Phase 2.5 checks: persistent per-project NetBeans index caches, cache
--- invalidation/rebuild rules, concurrent-session isolation, and cache
--- lifecycle commands (:NbRestart, :NbReload, :NbClearCache).
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/index.lua

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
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

local function touch_dir(path)
  vim.fn.mkdir(path, 'p')
  return path
end

local function set_java_filetype(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd('noautocmd setlocal filetype=java')
  end)
end

local function count_occurrences(text, needle)
  local count = 0
  local start = 1
  while true do
    local found = text:find(needle, start, true)
    if not found then
      return count
    end
    count = count + 1
    start = found + #needle
  end
end

local function log_line_count(path, line)
  local text = read_text(path) or ''
  local count = 0
  for found in (text .. '\n'):gmatch('(.-)\n') do
    if found == line then
      count = count + 1
    end
  end
  return count
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local saved_env = {
  HOME = vim.env.HOME,
  JAVA_HOME = vim.env.JAVA_HOME,
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
}
vim.env.HOME = vim.fs.joinpath(tmp, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.JAVA_HOME = nil
vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(tmp, 'config')

require('netbeans_lsp.progress').setup({ progress = false })
local notifications = {}
local original_notify = vim.notify
vim.notify = function(msg, level)
  notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end

vim.lsp.config['netbeans'] = {}
vim.lsp.enable('netbeans')

local index = require('netbeans_lsp.index')
local pidfile = require('netbeans_lsp.pidfile')
local state = require('netbeans_lsp.state')
local activation = require('netbeans_lsp.activation')
local root_mod = require('netbeans_lsp.root')

local function last_notification_contains(text)
  for i = #notifications, 1, -1 do
    if notifications[i].msg:find(text, 1, true) then
      return true
    end
  end
  return false
end

local function use_cache_env(name)
  vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache-' .. name)
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-' .. name)
  vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(tmp, 'config-' .. name)
  vim.fn.mkdir(vim.env.HOME, 'p')
end

local function make_project(name)
  local root = touch_dir(vim.fs.joinpath(tmp, name))
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion>',
    '  <dependencies><dependency><artifactId>one</artifactId></dependency></dependencies>',
    '</project>',
  })
  write_file(vim.fs.joinpath(root, 'module', 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion></project>',
  })
  write_file(vim.fs.joinpath(root, 'src', 'Main.java'), { 'class Main {}' })
  return root
end

local DEAD_WRITER_PID = 999999

local function test_index_lifecycle()
  use_cache_env('lifecycle')
  local root = make_project('index-lifecycle-project')
  local fp1 = index.fingerprint(root)
  check('fingerprint is deterministic', index.fingerprint(root), fp1)
  check('fingerprint is a sha256 hex string', type(fp1) == 'string' and #fp1 == 64, true)

  -- First open: cold cache, metadata and uniquely named generation created.
  local h1, reason1 = index.acquire(root, {
    netbeans_version = '32.0.1',
    launcher = '/fake/nbcode',
  })
  check('first acquire succeeds', type(h1), 'table')
  check('first acquire no error', reason1, nil)
  check('first acquire cold', h1 and h1.cache_hit, false)
  check('first acquire reason', h1 and h1.reason, 'first run')
  check('cache directory under cache path', h1 and vim.startswith(h1.cache_dir, vim.env.XDG_CACHE_HOME), true)
  check('cache directory outside project tree', h1 and not vim.startswith(h1.cache_dir, root), true)
  check('cache directory exists', h1 and vim.fn.isdirectory(h1.cache_dir), 1)
  check('cache generation name is unique', h1 and type(h1.generation) == 'string' and h1.generation:match('^cache%-%d+%-%d+%-%d+$') ~= nil, true)
  check('cache directory uses generation path', h1 and h1.cache_dir, vim.fs.joinpath(index.project_dir(root), h1.generation))
  local md1 = index.metadata(root)
  check('metadata persisted', type(md1), 'table')
  check('metadata schema', md1 and md1.schema, index.SCHEMA)
  check('metadata root canonical', md1 and md1.root, activation.canonical(root))
  check('metadata netbeans version', md1 and md1.netbeans_version, '32.0.1')
  check('metadata fingerprint', md1 and md1.fingerprint, fp1)
  check('metadata first opens', md1 and md1.opens, 1)
  check('metadata starts in progress', md1 and md1.ready, false)
  check('metadata generation matches handle', md1 and md1.generation, h1.generation)

  local sentinel = vim.fs.joinpath(h1.cache_dir, 'index', 'sentinel.dat')
  write_file(sentinel, { 'cold-cache' })
  local session1 = state.new_launch(root, {})
  local attached1, attach_err1 = index.attach_session(h1, session1)
  check('session attach succeeds', attached1, true)
  check('session attach no error', attach_err1, nil)
  check('session marked persistent', session1.index_mode, 'persistent')
  check('session cache cold flag', session1.cache_hit, false)
  check('session cache dir recorded', session1.cache_dir, h1.cache_dir)
  check('session index symlink is generation path', vim.uv.fs_readlink(vim.fs.joinpath(session1.userdir, 'var', 'cache')), h1.cache_dir)
  check(
    'persistent cache visible through session userdir',
    vim.fn.filereadable(vim.fs.joinpath(session1.userdir, 'var', 'cache', 'index', 'sentinel.dat')),
    1
  )
  check('session userdir remains isolated', session1.userdir ~= h1.cache_dir, true)
  check(
    'session userdir under session directory',
    vim.startswith(session1.userdir, vim.fs.joinpath(vim.env.XDG_CACHE_HOME, 'nvim', 'netbeans-lsp.nvim', 'sessions')),
    true
  )
  check('mark ready refuses before writer is recorded', index.mark_ready(h1), false)
  local writer_ok1, writer_err1 = index.set_writer(h1, DEAD_WRITER_PID)
  check('set writer succeeds', writer_ok1, true)
  check('set writer no error', writer_err1, nil)
  check('metadata writer pid recorded', index.metadata(root).writer_pid, DEAD_WRITER_PID)
  check('metadata still in progress before indexing signal', index.metadata(root).ready, false)
  check('mark ready succeeds after writer recorded', index.mark_ready(h1), true)
  check('metadata ready after indexing signal', index.metadata(root).ready, true)
  check('metadata ready timestamp recorded', type(index.metadata(root).ready_at), 'number')
  check('mark clean exit succeeds', index.mark_exit(h1, 0, 0), true)
  check('metadata clean exit recorded', index.metadata(root).clean_exit, true)
  index.release_session(session1)
  check('releasing session releases lock', h1.released, true)

  -- Warm reopen starts a new in-progress writable session on the same cache.
  local h2, reason2 = index.acquire(root, {
    netbeans_version = '32.0.1',
    launcher = '/fake/nbcode',
  })
  check('warm acquire succeeds', type(h2), 'table')
  check('warm acquire no error', reason2, nil)
  check('warm acquire hit', h2 and h2.cache_hit, true)
  check('warm acquire reason', h2 and h2.reason, 'cache reused')
  check('warm acquire same cache dir', h2 and h2.cache_dir, h1.cache_dir)
  check('warm acquire same generation', h2 and h2.generation, h1.generation)
  check('warm acquire sentinel preserved', vim.fn.filereadable(sentinel), 1)
  local md2 = index.metadata(root)
  check('warm metadata opens increments', md2 and md2.opens, 2)
  check('warm metadata created_at preserved', md2 and md2.created_at, md1.created_at)
  check('warm metadata marked in progress', md2 and md2.ready, false)
  check('warm metadata writer cleared until spawned', md2 and md2.writer_pid, nil)
  local session2 = state.new_launch(root, {})
  check('warm session attach', index.attach_session(h2, session2), true)
  check('warm session hit flag', session2.cache_hit, true)
  check('warm session has distinct userdir', session2.userdir ~= session1.userdir, true)
  index.release_session(session2)

  -- Interrupted warm launch (never marked ready) is rejected on the next open.
  local h3 = index.acquire(root, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('interrupted warm cache rejected cold', h3 and h3.cache_hit, false)
  check('interrupted warm cache reason', h3 and h3.reason, 'cache incomplete')
  check('interrupted warm cache gets new generation', h3 and h3.cache_dir ~= h1.cache_dir, true)
  check('interrupted warm sentinel not reused', vim.fn.filereadable(vim.fs.joinpath(h3.cache_dir, 'index', 'sentinel.dat')), 0)
  check('set writer after invalidation', index.set_writer(h3, DEAD_WRITER_PID), true)
  check('mark ready after invalidation', index.mark_ready(h3), true)
  check('clean exit after invalidation', index.mark_exit(h3, 0, 0), true)
  local sentinel3 = vim.fs.joinpath(h3.cache_dir, 'index', 'sentinel3.dat')
  write_file(sentinel3, { 'cache3' })
  index.release(h3)

  -- Dependency/build change invalidates cache (including nested module files).
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion>',
    '  <dependencies><dependency><artifactId>two</artifactId></dependency></dependencies>',
    '</project>',
  })
  local changed_fp = index.fingerprint(root)
  check('root build file changes fingerprint', changed_fp ~= fp1, true)
  local h4 = index.acquire(root, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('dependency change invalidates cache', h4 and h4.cache_hit, false)
  check('dependency change reason', h4 and h4.reason, 'build files changed')
  check('dependency change gets new generation', h4 and h4.cache_dir ~= h3.cache_dir, true)
  check('dependency change removes old generation', vim.fn.isdirectory(h3.cache_dir), 0)
  check('dependency change clears old sentinel', vim.fn.filereadable(vim.fs.joinpath(h4.cache_dir, 'index', 'sentinel3.dat')), 0)
  check('dependency change updates fingerprint', index.metadata(root).fingerprint, changed_fp)
  check('dependency change set writer', index.set_writer(h4, DEAD_WRITER_PID), true)
  check('dependency change mark ready', index.mark_ready(h4), true)
  check('dependency change clean exit', index.mark_exit(h4, 0, 0), true)
  local sentinel4 = vim.fs.joinpath(h4.cache_dir, 'sentinel4.dat')
  write_file(sentinel4, { 'cache4' })
  index.release(h4)

  write_file(vim.fs.joinpath(root, 'module', 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion><artifactId>changed-module</artifactId></project>',
  })
  local nested_fp = index.fingerprint(root)
  check('nested build file changes fingerprint', nested_fp ~= changed_fp, true)
  local h5 = index.acquire(root, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('nested dependency change cold', h5 and h5.cache_hit, false)
  check('nested dependency change reason', h5 and h5.reason, 'build files changed')
  check('nested dependency change removes old generation', vim.fn.isdirectory(h4.cache_dir), 0)
  check('nested dependency change clears cache', vim.fn.filereadable(vim.fs.joinpath(h5.cache_dir, 'sentinel4.dat')), 0)
  check('nested dependency change set writer', index.set_writer(h5, DEAD_WRITER_PID), true)
  check('nested dependency change mark ready', index.mark_ready(h5), true)
  check('nested dependency change clean exit', index.mark_exit(h5, 0, 0), true)
  write_file(vim.fs.joinpath(h5.cache_dir, 'sentinel5.dat'), { 'cache5' })
  index.release(h5)

  -- NetBeans version change invalidates incompatible caches.
  local h6 = index.acquire(root, { netbeans_version = '33.0.0', launcher = '/fake/nbcode' })
  check('netbeans upgrade invalidates cache', h6 and h6.cache_hit, false)
  check('netbeans upgrade reason', h6 and h6.reason, 'NetBeans version changed')
  check('netbeans upgrade removes old generation', vim.fn.isdirectory(h5.cache_dir), 0)
  check('netbeans upgrade clears old cache', vim.fn.filereadable(vim.fs.joinpath(h6.cache_dir, 'sentinel5.dat')), 0)
  check('netbeans upgrade metadata version', index.metadata(root).netbeans_version, '33.0.0')
  check('netbeans upgrade set writer', index.set_writer(h6, 999998), true)
  check('netbeans upgrade mark ready', index.mark_ready(h6), true)
  check('netbeans upgrade clean exit', index.mark_exit(h6, 0, 0), true)
  index.release(h6)

  -- Launcher path change when version is unknown invalidates as well.
  local unknown_a = index.acquire(root, { launcher = '/fake/nbcode-a' })
  check('unknown version launcher version change cold', unknown_a and unknown_a.cache_hit, false)
  check('unknown version launcher version reason', unknown_a and unknown_a.reason, 'NetBeans version changed')
  check('unknown version launcher set writer', index.set_writer(unknown_a, DEAD_WRITER_PID), true)
  check('unknown version launcher mark ready', index.mark_ready(unknown_a), true)
  check('unknown version launcher clean exit', index.mark_exit(unknown_a, 0, 0), true)
  write_file(vim.fs.joinpath(unknown_a.cache_dir, 'launcher-sentinel.dat'), { 'a' })
  index.release(unknown_a)
  local unknown_b = index.acquire(root, { launcher = '/fake/nbcode-b' })
  check('unknown launcher change invalidates', unknown_b and unknown_b.cache_hit, false)
  check('unknown launcher change reason', unknown_b and unknown_b.reason, 'launcher changed')
  check('unknown launcher change removes old generation', vim.fn.isdirectory(unknown_a.cache_dir), 0)
  check(
    'unknown launcher change clears cache',
    vim.fn.filereadable(vim.fs.joinpath(unknown_b.cache_dir, 'launcher-sentinel.dat')),
    0
  )
  write_file(vim.fs.joinpath(unknown_b.cache_dir, 'missing-sentinel.dat'), { 'missing' })
  local keep_root = unknown_b.root
  local missing_cache = unknown_b.cache_dir
  index.release(unknown_b)

  -- Missing cache directory triggers rebuild.
  vim.fn.delete(missing_cache, 'rf')
  local h7 = index.acquire(root, { launcher = '/fake/nbcode-b' })
  check('missing cache rebuild cold', h7 and h7.cache_hit, false)
  check('missing cache reason', h7 and h7.reason, 'cache missing')
  check('missing cache root preserved', h7 and h7.root, keep_root)
  write_file(vim.fs.joinpath(h7.cache_dir, 'corrupt-sentinel.dat'), { 'corrupt' })
  index.release(h7)

  -- Corrupt metadata triggers rebuild without manual intervention.
  write_file(index.metadata_path(root), { '{ not valid json' })
  local h8 = index.acquire(root, { launcher = '/fake/nbcode-b' })
  check('corrupt metadata rebuild cold', h8 and h8.cache_hit, false)
  check('corrupt metadata reason', h8 and h8.reason, 'corrupt metadata')
  check(
    'corrupt metadata clears old payload from new generation',
    vim.fn.filereadable(vim.fs.joinpath(h8.cache_dir, 'corrupt-sentinel.dat')),
    0
  )
  check('corrupt metadata rewritten valid', index.metadata(root).schema, index.SCHEMA)
  check('corrupt metadata set writer', index.set_writer(h8, DEAD_WRITER_PID), true)
  check('corrupt metadata mark ready', index.mark_ready(h8), true)
  check('corrupt metadata clean exit', index.mark_exit(h8, 0, 0), true)
  write_file(vim.fs.joinpath(h8.cache_dir, 'clear-sentinel.dat'), { 'clear' })
  index.release(h8)

  -- Explicit clear removes all generations+metadata; next open rebuilds cold.
  local ok_clear, clear_res = index.clear(root)
  check('clear succeeds', ok_clear, true)
  check('clear reports cleared', clear_res and clear_res.cleared, true)
  check('clear removes cache directory', vim.fn.isdirectory(h8.cache_dir), 0)
  local md_after_clear, md_err = index.metadata(root)
  check('clear removes metadata', md_after_clear, nil)
  check('clear metadata error missing', md_err, 'missing')
  local ok_clear_again, clear_again = index.clear(root)
  check('clear missing cache succeeds', ok_clear_again, true)
  check('clear missing cache not cleared', clear_again and clear_again.cleared, false)
  local h9 = index.acquire(root, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('reopen after clear cold', h9 and h9.cache_hit, false)
  check('reopen after clear reason', h9 and h9.reason, 'first run')
  index.release(h9)

  -- Disabled indexing and standalone/rootless buffers never touch persistent cache.
  local h_disabled, disabled_reason = index.acquire(root, { enabled = false })
  check('disabled option skips cache', h_disabled, nil)
  check('disabled option reason', disabled_reason, 'disabled')
  local h_cfg_disabled, cfg_disabled_reason = index.acquire(root, {
    cfg = { index = { enabled = false } },
  })
  check('disabled config skips cache', h_cfg_disabled, nil)
  check('disabled config reason', cfg_disabled_reason, 'disabled')
  local h_nil, nil_reason = index.acquire(nil, {})
  check('rootless buffer skips cache', h_nil, nil)
  check('rootless buffer reason', nil_reason, 'standalone')
end

local function test_fingerprint_symlinks()
  local root = touch_dir(vim.fs.joinpath(tmp, 'index-symlink-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), { '<project></project>' })
  write_file(vim.fs.joinpath(root, 'src', 'Main.java'), { 'class Main {}' })
  local settings_target = vim.fs.joinpath(tmp, 'shared-settings.gradle')
  write_file(settings_target, { "// version one" })
  vim.uv.fs_symlink(settings_target, vim.fs.joinpath(root, 'settings.gradle'))
  local module = touch_dir(vim.fs.joinpath(root, 'module'))
  local module_target = vim.fs.joinpath(tmp, 'shared-build.gradle')
  write_file(module_target, { "// module one" })
  vim.uv.fs_symlink(module_target, vim.fs.joinpath(module, 'build.gradle'))
  -- Directory symlink cycle must be bounded and terminated.
  vim.uv.fs_symlink(root, vim.fs.joinpath(root, 'cycle'), { dir = true })
  local fp = index.fingerprint(root)
  check('symlink fingerprint deterministic with cycle', index.fingerprint(root), fp)
  write_file(settings_target, { "// version two" })
  local fp2 = index.fingerprint(root)
  check('symlinked root build file target changes fingerprint', fp2 ~= fp, true)
  write_file(module_target, { "// module two" })
  local fp3 = index.fingerprint(root)
  check('symlinked nested build file target changes fingerprint', fp3 ~= fp2, true)
end

local function test_cache_filesystem_errors_and_retry()
  use_cache_env('fs-errors')
  local root = make_project('index-fs-error-clear')
  local h1 = index.acquire(root, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('fs error fixture acquire', type(h1), 'table')
  check('fs error fixture set writer', index.set_writer(h1, DEAD_WRITER_PID), true)
  check('fs error fixture mark ready', index.mark_ready(h1), true)
  local sentinel = vim.fs.joinpath(h1.cache_dir, 'sentinel-0555.dat')
  write_file(sentinel, { 'protected' })
  local old_cache = h1.cache_dir
  index.release(h1)

  -- Nonempty 0555 cache: clear must report failure, keep sentinel, and release
  -- the lock so retries after permission repair work.
  vim.fn.setfperm(old_cache, 'r-xr-xr-x')
  local ok_clear, err_clear = index.clear(root)
  check('clear failure returns nil', ok_clear, nil)
  check('clear failure returns actual error', type(err_clear) == 'string' and not err_clear:find('in use', 1, true), true)
  check('clear failure keeps sentinel', vim.fn.filereadable(sentinel), 1)
  local ok_clear2, err_clear2 = index.clear(root)
  check('clear failure released lock (not busy)', ok_clear2, nil)
  check('clear retry while read-only not busy', type(err_clear2) == 'string' and not err_clear2:find('in use', 1, true), true)
  vim.fn.setfperm(old_cache, 'rwxr-xr-x')
  local ok_clear_repaired, clear_repaired = index.clear(root)
  check('clear succeeds after repair', ok_clear_repaired, true)
  check('clear repaired removes sentinel', vim.fn.filereadable(sentinel), 0)
  check('clear repaired reports cleared', clear_repaired and clear_repaired.cleared, true)

  -- Invalidation failure on 0555 old generation must fall back with error,
  -- preserve lock release, and rebuild cleanly after repair.
  local root2 = make_project('index-fs-error-invalidate')
  local h2 = index.acquire(root2, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('invalidation fixture acquire', type(h2), 'table')
  check('invalidation fixture set writer', index.set_writer(h2, DEAD_WRITER_PID), true)
  check('invalidation fixture mark ready', index.mark_ready(h2), true)
  local inv_sentinel = vim.fs.joinpath(h2.cache_dir, 'sentinel-inv.dat')
  write_file(inv_sentinel, { 'stale' })
  local inv_cache = h2.cache_dir
  local inv_gen = h2.generation
  index.release(h2)
  vim.fn.setfperm(inv_cache, 'r-xr-xr-x')
  write_file(vim.fs.joinpath(root2, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion><artifactId>changed-under-lock</artifactId></project>',
  })
  local h_inv_fail, inv_err = index.acquire(root2, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('invalidation delete failure returns nil', h_inv_fail, nil)
  check('invalidation delete failure returns actual error', type(inv_err) == 'string' and not inv_err:find('in use', 1, true), true)
  check('invalidation delete failure keeps sentinel', vim.fn.filereadable(inv_sentinel), 1)
  local h_inv_fail2, inv_err2 = index.acquire(root2, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('invalidation failure released lock', h_inv_fail2, nil)
  check('invalidation retry while read-only not busy', type(inv_err2) == 'string' and not inv_err2:find('in use', 1, true), true)
  vim.fn.setfperm(inv_cache, 'rwxr-xr-x')
  local h_repaired = index.acquire(root2, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('invalidation succeeds after repair', type(h_repaired), 'table')
  check('invalidation rebuilt cold', h_repaired and h_repaired.cache_hit, false)
  check('invalidation repair reason', h_repaired and h_repaired.reason, 'build files changed')
  check('invalidation repair new generation', h_repaired and h_repaired.generation ~= inv_gen, true)
  check('invalidation repair old cache removed', vim.fn.isdirectory(inv_cache), 0)
  check('invalidation repair sentinel gone', vim.fn.filereadable(inv_sentinel), 0)
  index.release(h_repaired)

  -- Thrown mkdir error after lock acquisition releases lock; retry succeeds.
  local root3 = make_project('index-fs-error-mkdir')
  local original_mkdir = vim.fn.mkdir
  local injected = false
  vim.fn.mkdir = function(path, flags)
    if type(path) == 'string' and vim.fs.basename(path):match('^cache%-%d') then
      injected = true
      error('injected mkdir failure')
    end
    return original_mkdir(path, flags)
  end
  local h_mkdir_fail, mkdir_err = index.acquire(root3, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  vim.fn.mkdir = original_mkdir
  check('mkdir failure injected after lock', injected, true)
  check('mkdir failure returns nil', h_mkdir_fail, nil)
  check(
    'mkdir failure returns actual error',
    type(mkdir_err) == 'string' and mkdir_err:find('injected mkdir failure', 1, true) ~= nil,
    true
  )
  local h_retry, retry_err = index.acquire(root3, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('mkdir failure released lock for retry', type(h_retry), 'table')
  check('mkdir retry has no error', retry_err, nil)
  check('mkdir retry cold', h_retry and h_retry.cache_hit, false)
  index.release(h_retry)
end

local function test_index_clear_all_and_cross_process_lock()
  use_cache_env('concurrency')
  local root_a = make_project('index-concurrency-a')
  local root_b = make_project('index-concurrency-b')

  local h_a = index.acquire(root_a, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  local h_b = index.acquire(root_b, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  check('concurrency fixtures acquired', type(h_a) == 'table' and type(h_b) == 'table', true)
  write_file(vim.fs.joinpath(h_a.cache_dir, 'a.dat'), { 'a' })
  write_file(vim.fs.joinpath(h_b.cache_dir, 'b.dat'), { 'b' })
  index.release(h_a)
  index.release(h_b)

  local all_res = index.clear_all()
  check('clear_all clears both caches', all_res.cleared, 2)
  check('clear_all no skipped', #all_res.skipped, 0)
  local all_again = index.clear_all()
  check('clear_all skips empty project dirs', all_again.cleared, 0)

  -- A held cache is skipped by clear_all until released.
  local h_a2 = index.acquire(root_a, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  local h_b2 = index.acquire(root_b, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })
  write_file(vim.fs.joinpath(h_a2.cache_dir, 'a2.dat'), { 'a2' })
  write_file(vim.fs.joinpath(h_b2.cache_dir, 'b2.dat'), { 'b2' })
  index.release(h_b2)
  local partial = index.clear_all()
  check('clear_all clears unlocked cache while one held', partial.cleared, 1)
  check('clear_all reports held cache skipped', #partial.skipped, 1)
  check('clear_all preserves held cache', vim.fn.filereadable(vim.fs.joinpath(h_a2.cache_dir, 'a2.dat')), 1)
  index.release(h_a2)
  local after_release = index.clear_all()
  check('clear_all clears released cache', after_release.cleared, 1)

  -- Cross-process lock: a second Neovim session gets busy, not shared cache.
  local root_c = make_project('index-concurrency-c')
  local ready = vim.fs.joinpath(tmp, 'index-lock-ready')
  local release = vim.fs.joinpath(tmp, 'index-lock-release')
  local done = vim.fs.joinpath(tmp, 'index-lock-done')
  local worker = vim.fs.joinpath(tmp, 'index_lock_worker.lua')
  local this_file = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))
  local repo_root = vim.fs.dirname(vim.fs.dirname(this_file))
  write_file(worker, {
    "local index = require('netbeans_lsp.index')",
    "local root = os.getenv('NB_INDEX_ROOT')",
    "local handle, err = index.acquire(root, { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })",
    "if not handle then",
    "  vim.fn.writefile({ 'ERR:' .. tostring(err) }, os.getenv('NB_INDEX_READY'))",
    "  vim.cmd('qa!')",
    '  return',
    'end',
    'index.set_writer(handle, vim.uv.os_getpid())',
    'index.mark_ready(handle)',
    "vim.fn.writefile({ 'READY:' .. handle.cache_dir }, os.getenv('NB_INDEX_READY'))",
    "local release = os.getenv('NB_INDEX_RELEASE')",
    'vim.wait(10000, function()',
    '  return vim.fn.filereadable(release) == 1',
    'end, 20)',
    'index.mark_exit(handle, 0, 0)',
    'index.release(handle)',
    "vim.fn.writefile({ 'DONE' }, os.getenv('NB_INDEX_DONE'))",
    "vim.cmd('qa!')",
  })
  local env = vim.fn.environ()
  env.HOME = vim.env.HOME
  env.XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME
  env.XDG_DATA_HOME = vim.env.XDG_DATA_HOME
  env.XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME
  env.NB_INDEX_ROOT = root_c
  env.NB_INDEX_READY = ready
  env.NB_INDEX_RELEASE = release
  env.NB_INDEX_DONE = done
  local proc = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    worker,
  }, { text = true, env = env })
  local worker_ready = vim.wait(5000, function()
    return vim.fn.filereadable(ready) == 1
  end, 20)
  check('cross-process worker acquired cache', worker_ready, true)
  local ready_text = read_text(ready) or ''
  check('cross-process worker ready line', ready_text:find('READY:', 1, true) ~= nil, true)
  local parent_handle, parent_err = index.acquire(root_c, {
    netbeans_version = '32.0.1',
    launcher = '/fake/nbcode',
  })
  check('cross-process second session denied shared cache', parent_handle, nil)
  check('cross-process second session gets busy', type(parent_err) == 'string' and parent_err:find('busy', 1, true) ~= nil, true)
  write_file(vim.fs.joinpath(index.cache_dir(root_c), 'worker-sentinel.dat'), { 'worker' })
  write_file(release, { 'release' })
  local worker_result = proc:wait()
  check('cross-process worker exits cleanly', worker_result.code, 0)
  check('cross-process worker finished', vim.fn.filereadable(done), 1)
  check(
    'cross-process worker persistent cache preserved',
    vim.fn.filereadable(vim.fs.joinpath(index.cache_dir(root_c), 'worker-sentinel.dat')),
    1
  )
  local after_worker = index.acquire(root_c, {
    netbeans_version = '32.0.1',
    launcher = '/fake/nbcode',
  })
  check('cross-process cache reused after worker exits', after_worker and after_worker.cache_hit, true)
  check('cross-process cache opens count', index.metadata(root_c).opens, 2)
  index.release(after_worker)
end

local function make_fake_jdk(name)
  local home = vim.fs.joinpath(tmp, name)
  write_file(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="21.0.2"',
    'IMPLEMENTOR="Temurin"',
  })
  write_file(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(home, 'bin', 'java'), 'rwxr-xr-x')
  return home
end

local function make_fake_server(script, log_path, opts)
  opts = opts or {}
  local eof_branch = opts.stay_alive_after_eof
      and '    if not line then while true do vim.wait(1000) end end'
    or '    if not line then eof = true; break end'
  local completion_method = opts.completion_method or 'window/showStatusBarMessage'
  local completion_params = completion_method == 'window/showMessage'
      and "{ type = 3, message = 'Indexing completed.' }"
    or "{ timeout = 0, type = 3, message = 'Indexing completed.' }"
  local completion_send = "        send({ jsonrpc = '2.0', method = '"
    .. completion_method
    .. "', params = "
    .. completion_params
    .. ' })'
  local lines = {
    'local log_path = [[' .. log_path .. ']]',
    'local function log(line)',
    "  local fd = io.open(log_path, 'a')",
    '  if fd then fd:write(line .. "\\n"); fd:close() end',
    'end',
    'local function send(message)',
    '  local body = vim.json.encode(message)',
    '  io.write("Content-Length: " .. #body .. "\\r\\n\\r\\n" .. body)',
    '  io.flush()',
    'end',
    'local function respond(id, result)',
    "  send({ jsonrpc = '2.0', id = id, result = result })",
    'end',
    'log("start")',
    'while true do',
    '  local headers = {}',
    '  local eof = false',
    '  while true do',
    "    local line = io.read('*l')",
    eof_branch,
    "    line = line:gsub('\\r$', '')",
    "    if line == '' then break end",
    "    local k, v = line:match('^([^:]+):%s*(.*)$')",
    '    if k then headers[k:lower()] = v end',
    '  end',
    '  if eof then break end',
    "  local length = tonumber(headers['content-length'] or '')",
    '  if not length then break end',
    '  local body = io.read(length) or ""',
    '  local ok, msg = pcall(vim.json.decode, body)',
    "  if not ok or type(msg) ~= 'table' then break end",
    '  local method = msg.method',
    '  if method then',
    '    local suffix = ""',
    "    if type(msg.params) == 'table' and type(msg.params.textDocument) == 'table' then",
    "      suffix = ':' .. tostring(msg.params.textDocument.uri)",
    '    end',
    '    log(method .. suffix)',
  }
  if opts.completion_before_initialize_response then
    vim.list_extend(lines, {
      "    if method == 'initialize' then",
      "      if vim.env.NB_FAKE_SEND_INDEXED ~= '0' then",
      completion_send,
      '      end',
      '      respond(msg.id, { capabilities = { textDocumentSync = { openClose = true, change = 1 } } })',
      "    elseif method == 'initialized' then",
      '      -- early completion already sent before initialize response',
      "    elseif method == 'shutdown' then",
      '      respond(msg.id, vim.NIL)',
      "    elseif method == 'exit' then",
      '      break',
      '    elseif msg.id ~= nil then',
      '      respond(msg.id, vim.NIL)',
      '    end',
      '  elseif msg.id ~= nil then',
      '    respond(msg.id, vim.NIL)',
      '  end',
      'end',
    })
  else
    vim.list_extend(lines, {
      "    if method == 'initialize' then",
      '      respond(msg.id, { capabilities = { textDocumentSync = { openClose = true, change = 1 } } })',
      "    elseif method == 'initialized' then",
      "      if vim.env.NB_FAKE_SEND_INDEXED ~= '0' then",
      completion_send,
      '      end',
      "    elseif method == 'shutdown' then",
      '      respond(msg.id, vim.NIL)',
      "    elseif method == 'exit' then",
      '      break',
      '    elseif msg.id ~= nil then',
      '      respond(msg.id, vim.NIL)',
      '    end',
      '  elseif msg.id ~= nil then',
      '    respond(msg.id, vim.NIL)',
      '  end',
      'end',
    })
  end
  write_file(script, lines)
end

local function make_fake_launcher(path, script)
  write_file(path, {
    '#!/bin/sh',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. script .. '"',
  })
  vim.fn.setfperm(path, 'rwxr-xr-x')
end

local function open_java(bufs, path)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, path)
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  bufs[#bufs + 1] = buf
  return buf
end

local function stop_all_clients()
  local clients = vim.lsp.get_clients({ name = 'netbeans' })
  if #clients == 0 then
    return true
  end
  local ids = {}
  for _, client in ipairs(clients) do
    ids[client.id] = true
    client:stop(1000)
  end
  local gone = vim.wait(3000, function()
    for id in pairs(ids) do
      if vim.lsp.get_client_by_id(id) then
        return false
      end
    end
    return true
  end, 20)
  for id in pairs(ids) do
    if state.for_client(id) then
      gone = false
    end
  end
  return gone
end

local function wait_cache_ready(root, timeout)
  return vim.wait(timeout or 5000, function()
    local metadata = index.metadata(root)
    return metadata ~= nil and metadata.ready == true
  end, 20)
end

local function wait_cache_writer(root)
  local writer_pid
  vim.wait(5000, function()
    local metadata = index.metadata(root)
    writer_pid = metadata and metadata.writer_pid
    return type(writer_pid) == 'number'
  end, 20)
  return writer_pid
end

local function wait_for_client(log_path, expected_starts, expected_initialized, timeout)
  local ready = vim.wait(timeout or 5000, function()
    local clients = vim.lsp.get_clients({ name = 'netbeans' })
    if #clients ~= 1 then
      return false
    end
    local text = read_text(log_path) or ''
    return log_line_count(log_path, 'start') >= expected_starts
      and log_line_count(log_path, 'initialized') >= (expected_initialized or expected_starts)
      and text:find('textDocument/didOpen', 1, true) ~= nil
  end, 20)
  return ready, vim.lsp.get_clients({ name = 'netbeans' })[1]
end

local function write_worker_script(path)
  write_file(path, {
    "local plugin = require('netbeans_lsp')",
    "local state = require('netbeans_lsp.state')",
    "plugin.setup({",
    "  profile = 'core',",
    "  launcher = os.getenv('NB_INDEX_WORKER_LAUNCHER'),",
    "  jdk_home = os.getenv('NB_INDEX_WORKER_JDK'),",
    '  progress = false,',
    '  activation = { trust = false },',
    '  index = { enabled = true },',
    '})',
    "local buf = vim.api.nvim_create_buf(true, false)",
    "vim.api.nvim_buf_set_name(buf, os.getenv('NB_INDEX_WORKER_JAVA'))",
    'vim.api.nvim_buf_call(buf, function()',
    "  vim.cmd('noautocmd setlocal filetype=java')",
    'end)',
    "vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })",
    'local found = vim.wait(8000, function()',
    "  return #vim.lsp.get_clients({ name = 'netbeans' }) == 1",
    'end, 20)',
    "local client = vim.lsp.get_clients({ name = 'netbeans' })[1]",
    'local session = client and state.for_client(client.id) or nil',
    'local result = {',
    '  found = found and client ~= nil and session ~= nil,',
    "  mode = session and session.index_mode or nil,",
    "  reason = session and session.index_reason or nil,",
    "  cache_dir = session and session.cache_dir or nil,",
    "  persistent = session and session.persistent_index == true or false,",
    "  cache_link = session and session.cache_link or nil,",
    '}',
    "vim.fn.writefile({ vim.json.encode(result) }, os.getenv('NB_INDEX_WORKER_RESULT'))",
    'if client then',
    '  client:stop(1000)',
    '  vim.wait(3000, function()',
    "    return #vim.lsp.get_clients({ name = 'netbeans' }) == 0",
    '  end, 20)',
    'end',
    "vim.cmd('qa!')",
  })
end

local function test_failed_launch_releases_cache_lock()
  use_cache_env('failed-launch')
  local jdk = make_fake_jdk('index-failed-launch-jdk21')
  local project = make_project('index-failed-launch-project')
  local failing_launcher = vim.fs.joinpath(tmp, 'index-failed-launch-launcher')
  write_file(failing_launcher, {
    '#!/bin/sh',
    'exit 1',
  })
  vim.fn.setfperm(failing_launcher, 'rwxr-xr-x')
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = failing_launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project, 'src', 'Main.java'))
  set_java_filetype(buf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  local attempted = vim.wait(5000, function()
    return index.metadata(project) ~= nil
      and #vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }) == 0
  end, 20)
  check('failed launcher attempted start and exited', attempted, true)
  vim.wait(100)
  local metadata_after_failure = index.metadata(project)
  check('failed launch leaves unready metadata', metadata_after_failure and metadata_after_failure.ready, false)
  local retry, err = index.acquire(project, { launcher = failing_launcher })
  check('failed launch releases persistent cache lock', type(retry), 'table')
  check('failed launch retry has no lock error', err, nil)
  check('failed launch retry rebuilds incomplete cache', retry and retry.cache_hit, false)
  check('failed launch retry reason', retry and retry.reason, 'cache incomplete')
  index.release(retry)
  vim.api.nvim_buf_delete(buf, { force = true })
  stop_all_clients()
end

local function test_plugin_persistent_cache_and_commands()
  use_cache_env('plugin')
  local jdk = make_fake_jdk('index-plugin-jdk21')
  local project = make_project('index-plugin-project')
  local log_path = vim.fs.joinpath(tmp, 'index-plugin.log')
  local server_script = vim.fs.joinpath(tmp, 'index_plugin_fake_lsp.lua')
  make_fake_server(server_script, log_path)
  local launcher = vim.fs.joinpath(tmp, 'index-plugin-launcher')
  make_fake_launcher(launcher, server_script)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  check('index plugin setup configured', plugin.config.setup_error, nil)

  local bufs = {}
  local first_buf = open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
  local ready1, client1 = wait_for_client(log_path, 1)
  check('first plugin launch initialized', ready1, true)
  check('first plugin launch indexed publishes ready cache', wait_cache_ready(project), true)
  check('first plugin launch one client', client1 ~= nil, true)
  local session1 = client1 and state.for_client(client1.id)
  check('first session gets persistent cache', session1 and session1.index_mode, 'persistent')
  check('first session cache cold', session1 and session1.cache_hit, false)
  check('first session reason first run', session1 and session1.index_reason, 'first run')
  check('first session cache dir matches index', session1 and session1.cache_dir, index.cache_dir(project))
  check('first session cache symlink', session1 and vim.uv.fs_readlink(session1.cache_link), session1 and session1.cache_dir)
  check('first launch starts one server', log_line_count(log_path, 'start'), 1)
  check('first launch metadata opens', index.metadata(project).opens, 1)
  check('first launch metadata ready after indexing', index.metadata(project).ready, true)
  local sentinel1 = vim.fs.joinpath(index.cache_dir(project), 'index', 'plugin-sentinel.dat')
  write_file(sentinel1, { 'plugin-cache' })
  check('plugin cache sentinel written', vim.fn.filereadable(sentinel1), 1)
  check('plugin cache outside projecttree', not vim.startswith(index.cache_dir(project), project), true)

  check('first client stops cleanly', stop_all_clients(), true)

  -- Warm reopen through native LSP reuses cache but keeps a unique session userdir.
  local second_buf = open_java(bufs, vim.fs.joinpath(project, 'src', 'Second.java'))
  local ready2, client2 = wait_for_client(log_path, 2)
  check('second plugin launch initialized', ready2, true)
  check('second plugin launch indexing publishes ready warm cache', wait_cache_ready(project), true)
  local session2 = client2 and state.for_client(client2.id)
  check('second session gets persistent cache', session2 and session2.index_mode, 'persistent')
  check('second session cache warm', session2 and session2.cache_hit, true)
  check('second session reason reused', session2 and session2.index_reason, 'cache reused')
  check('second session same cache dir', session2 and session2.cache_dir, index.cache_dir(project))
  check('second session cache sentinel preserved', vim.fn.filereadable(sentinel1), 1)
  check('second session unique userdir', session2 and session1 and session2.userdir ~= session1.userdir, true)
  check('second launch starts second server', log_line_count(log_path, 'start'), 2)
  check('second launch metadata opens', index.metadata(project).opens, 2)
  check('second launch metadata ready after indexing', index.metadata(project).ready, true)
  check('second client attached to buffer', client2 and vim.lsp.buf_is_attached(second_buf, client2.id), true)

  -- Health reports persistent cache reuse.
  local healthcheck = require('netbeans_lsp.healthcheck')
  local original_health = vim.health
  local health_lines = {}
  vim.health = {
    start = function() end,
    ok = function(msg) health_lines[#health_lines + 1] = msg end,
    info = function(msg) health_lines[#health_lines + 1] = msg end,
    warn = function(msg) health_lines[#health_lines + 1] = msg end,
    error = function(msg) health_lines[#health_lines + 1] = msg end,
  }
  healthcheck.check()
  vim.health = original_health
  local health_text = table.concat(health_lines, '\n')
  check('health reports persistent index path', health_text:find('persistent index: ' .. index.cache_dir(project), 1, true) ~= nil, true)
  check('health reports reused cache', health_text:find('(reused)', 1, true) ~= nil, true)
  check('health reports persistent cache directory', health_text:find('persistent index cache directory: ', 1, true) ~= nil, true)

  -- A second Neovim process on the same project gets an isolated cache while
  -- the first process holds the project lock, and leaves the held cache intact.
  local worker_result = vim.fs.joinpath(tmp, 'index-plugin-worker-result.json')
  local worker_script = vim.fs.joinpath(tmp, 'index_worker.lua')
  local worker_log = vim.fs.joinpath(tmp, 'index-plugin-worker.log')
  local worker_server = vim.fs.joinpath(tmp, 'index_plugin_worker_lsp.lua')
  make_fake_server(worker_server, worker_log)
  local worker_launcher = vim.fs.joinpath(tmp, 'index-plugin-worker-launcher')
  make_fake_launcher(worker_launcher, worker_server)
  write_worker_script(worker_script)
  local env = vim.fn.environ()
  env.HOME = vim.env.HOME
  env.XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME
  env.XDG_DATA_HOME = vim.env.XDG_DATA_HOME
  env.XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME
  env.NB_INDEX_WORKER_LAUNCHER = worker_launcher
  env.NB_INDEX_WORKER_JDK = jdk
  env.NB_INDEX_WORKER_JAVA = vim.fs.joinpath(project, 'src', 'Worker.java')
  env.NB_INDEX_WORKER_RESULT = worker_result
  local worker_proc = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')))),
    '-l',
    worker_script,
  }, { text = true, env = env })
  local worker_done = vim.wait(10000, function()
    return vim.fn.filereadable(worker_result) == 1
  end, 20)
  check('second Neovim session produced result', worker_done, true)
  local worker_text = read_text(worker_result) or '{}'
  local ok_json, worker_data = pcall(vim.json.decode, worker_text)
  check('second Neovim session result JSON', ok_json, true)
  check('second Neovim session started server', worker_data and worker_data.found, true)
  check('second Neovim session isolated mode', worker_data and worker_data.mode, 'isolated')
  check(
    'second Neovim session reason busy',
    worker_data and type(worker_data.reason) == 'string' and worker_data.reason:find('busy', 1, true) ~= nil,
    true
  )
  check('second Neovim session not persistent', worker_data and worker_data.persistent, false)
  check('second Neovim session no persistent symlink', worker_data and worker_data.cache_link, nil)
  local worker_exit = worker_proc:wait()
  check('second Neovim session exits cleanly', worker_exit.code, 0)
  check('first session cache sentinel survives concurrent second session', vim.fn.filereadable(sentinel1), 1)
  check('first session metadata untouched by second session', index.metadata(project).opens, 2)
  check('first session client still active', #vim.lsp.get_clients({ name = 'netbeans' }), 1)

  -- :NbRestart restarts the server and reattaches its buffers while reusing the cache.
  local sentinel2 = vim.fs.joinpath(index.cache_dir(project), 'index', 'restart-sentinel.dat')
  write_file(sentinel2, { 'restart' })
  local old_client_id = client2 and client2.id
  notifications = {}
  vim.cmd('NbRestart')
  local restarted = vim.wait(8000, function()
    local clients = vim.lsp.get_clients({ name = 'netbeans' })
    return #clients == 1
      and clients[1].id ~= old_client_id
      and log_line_count(log_path, 'start') == 3
      and vim.lsp.buf_is_attached(second_buf, clients[1].id)
  end, 20)
  check(':NbRestart restarts server and reattaches buffer', restarted, true)
  check(':NbRestart indexing completes warm cache', wait_cache_ready(project), true)
  local restart_client = vim.lsp.get_clients({ name = 'netbeans' })[1]
  local restart_session = restart_client and state.for_client(restart_client.id)
  check(':NbRestart session persistent', restart_session and restart_session.index_mode, 'persistent')
  check(':NbRestart cache warm reused', restart_session and restart_session.cache_hit, true)
  check(':NbRestart sentinel preserved', vim.fn.filereadable(sentinel2), 1)
  check(':NbRestart metadata opens increments', index.metadata(project).opens, 3)
  check(':NbRestart metadata ready', index.metadata(project).ready, true)

  -- Build file change invalidates the cache on next normal launch.
  check('restarted client stops before dependency change', stop_all_clients(), true)
  write_file(vim.fs.joinpath(project, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion>',
    '  <dependencies><dependency><artifactId>changed</artifactId></dependency></dependencies>',
    '</project>',
  })
  local third_buf = open_java(bufs, vim.fs.joinpath(project, 'src', 'Third.java'))
  local ready3, client3 = wait_for_client(log_path, 4)
  check('dependency-changed launch initialized', ready3, true)
  check('dependency-changed launch indexes ready', wait_cache_ready(project), true)
  local session3 = client3 and state.for_client(client3.id)
  check('dependency-changed launch cold', session3 and session3.cache_hit, false)
  check('dependency-changed reason', session3 and session3.index_reason, 'build files changed')
  check('dependency-changed clears old sentinel', vim.fn.filereadable(sentinel2), 0)
  check('dependency-changed metadata opens reset', index.metadata(project).opens, 1)
  local sentinel3 = vim.fs.joinpath(index.cache_dir(project), 'index', 'reload-sentinel.dat')
  write_file(sentinel3, { 'reload' })

  -- :NbReload clears the persistent cache, restarts and reattaches buffers.
  local before_reload_id = client3 and client3.id
  notifications = {}
  vim.cmd('NbReload')
  local reloaded = vim.wait(8000, function()
    local clients = vim.lsp.get_clients({ name = 'netbeans' })
    return #clients == 1
      and clients[1].id ~= before_reload_id
      and log_line_count(log_path, 'start') == 5
      and vim.lsp.buf_is_attached(third_buf, clients[1].id)
  end, 20)
  check(':NbReload restarts server and reattaches buffer', reloaded, true)
  check(':NbReload indexing completes ready cache', wait_cache_ready(project), true)
  local reload_client = vim.lsp.get_clients({ name = 'netbeans' })[1]
  local reload_session = reload_client and state.for_client(reload_client.id)
  check(':NbReload session persistent', reload_session and reload_session.index_mode, 'persistent')
  check(':NbReload cache rebuilt cold', reload_session and reload_session.cache_hit, false)
  check(':NbReload reason first run', reload_session and reload_session.index_reason, 'first run')
  check(':NbReload clears old sentinel', vim.fn.filereadable(sentinel3), 0)
  check(':NbReload metadata opens reset', index.metadata(project).opens, 1)
  check(':NbReload metadata ready', index.metadata(project).ready, true)

  -- :NbClearCache stops the active client using the cache and removes it; next
  -- start rebuilds from scratch.
  local sentinel4 = vim.fs.joinpath(index.cache_dir(project), 'index', 'clear-sentinel.dat')
  write_file(sentinel4, { 'clear' })
  local before_clear_id = reload_client and reload_client.id
  notifications = {}
  vim.cmd('NbClearCache')
  check(':NbClearCache stops active client', #vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }), 0)
  check(':NbClearCache removes cache directory', vim.fn.isdirectory(index.cache_dir(project)), 0)
  check(':NbClearCache removes metadata', index.metadata(project), nil)
  check(':NbClearCache sentinel gone', vim.fn.filereadable(sentinel4), 0)
  check(':NbClearCache notifies cleared cache', last_notification_contains('cleared persistent NetBeans index cache'), true)
  check(':NbClearCache stopped old client', vim.lsp.get_client_by_id(before_clear_id), nil)
  local clear_buf = open_java(bufs, vim.fs.joinpath(project, 'src', 'Clear.java'))
  local ready4, client4 = wait_for_client(log_path, 6)
  check('post-clear launch initialized', ready4, true)
  check('post-clear launch indexes ready', wait_cache_ready(project), true)
  local session4 = client4 and state.for_client(client4.id)
  check('post-clear launch cold', session4 and session4.cache_hit, false)
  check('post-clear launch reason', session4 and session4.index_reason, 'first run')
  check('post-clear launch metadata opens', index.metadata(project).opens, 1)
  check('post-clear client attached', client4 and vim.lsp.buf_is_attached(clear_buf, client4.id), true)

  -- :NbClearCache all clears all project caches and stops active clients.
  local sentinel5 = vim.fs.joinpath(index.cache_dir(project), 'index', 'clear-all-sentinel.dat')
  write_file(sentinel5, { 'all' })
  vim.cmd('NbClearCache all')
  check(':NbClearCache all stops active clients', #vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }), 0)
  check(':NbClearCache all removes cache', vim.fn.isdirectory(index.cache_dir(project)), 0)
  check(':NbClearCache all removes metadata', index.metadata(project), nil)
  check(':NbClearCache all sentinel gone', vim.fn.filereadable(sentinel5), 0)

  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  stop_all_clients()

  -- index.enabled=false keeps per-session isolated caches and creates no
  -- persistent project cache.
  use_cache_env('disabled')
  local jdk_disabled = make_fake_jdk('index-disabled-jdk21')
  local disabled_project = make_project('index-disabled-project')
  local disabled_log = vim.fs.joinpath(tmp, 'index-disabled.log')
  local disabled_server = vim.fs.joinpath(tmp, 'index_disabled_fake_lsp.lua')
  make_fake_server(disabled_server, disabled_log)
  local disabled_launcher = vim.fs.joinpath(tmp, 'index-disabled-launcher')
  make_fake_launcher(disabled_launcher, disabled_server)
  plugin.setup({
    profile = 'core',
    launcher = disabled_launcher,
    jdk_home = jdk_disabled,
    progress = false,
    activation = { trust = false },
    index = { enabled = false },
  })
  local disabled_buf = open_java({}, vim.fs.joinpath(disabled_project, 'src', 'Main.java'))
  local disabled_ready, disabled_client = wait_for_client(disabled_log, 1)
  check('disabled index launch initialized', disabled_ready, true)
  local disabled_session = disabled_client and state.for_client(disabled_client.id)
  check('disabled index session isolated', disabled_session and disabled_session.index_mode, 'isolated')
  check('disabled index reason', disabled_session and disabled_session.index_reason, 'disabled')
  check('disabled index no cache symlink', disabled_session and disabled_session.cache_link, nil)
  check('disabled index no persistent cache dir', vim.fn.isdirectory(index.cache_dir(disabled_project)), 0)
  check('disabled index no persistent metadata', index.metadata(disabled_project), nil)
  check(
    'disabled index has no var/cache symlink',
    disabled_session and vim.uv.fs_readlink(vim.fs.joinpath(disabled_session.userdir, 'var', 'cache')),
    nil
  )
  stop_all_clients()
  vim.api.nvim_buf_delete(disabled_buf, { force = true })
end

local function test_clean_exit_requirement()
  use_cache_env('clean-exit')
  local root = make_project('index-clean-exit-project')
  local opts = { netbeans_version = '32.0.1', launcher = '/fake/nbcode' }
  local h1 = index.acquire(root, opts)
  check('clean exit fixture acquire', type(h1), 'table')
  check('clean exit fixture set writer', index.set_writer(h1, DEAD_WRITER_PID), true)
  check('clean exit fixture mark ready', index.mark_ready(h1), true)
  local sentinel1 = vim.fs.joinpath(h1.cache_dir, 'unclean-sentinel.dat')
  write_file(sentinel1, { 'unclean' })
  check('unclean exit signal recorded', index.mark_exit(h1, 0, 9), true)
  check('unclean metadata clean_exit false', index.metadata(root).clean_exit, false)
  local owner1 = index.generation_owner(root, h1.generation)
  check('unclean owner clean_exit false', owner1 and owner1.clean_exit, false)
  check('unclean owner state', owner1 and owner1.state, 'exited_unclean')
  index.release(h1)
  local h2 = index.acquire(root, opts)
  check('unclean exit after indexing rejected', h2 and h2.cache_hit, false)
  check('unclean exit reason', h2 and h2.reason, 'writer exit not confirmed')
  check('unclean exit gets new generation', h2 and h2.cache_dir ~= h1.cache_dir, true)
  check('unclean exit removes dead old generation', vim.fn.isdirectory(h1.cache_dir), 0)
  check('unclean exit sentinel not reused', vim.fn.filereadable(vim.fs.joinpath(h2.cache_dir, 'unclean-sentinel.dat')), 0)
  check('clean fixture set writer', index.set_writer(h2, DEAD_WRITER_PID), true)
  check('clean fixture mark ready', index.mark_ready(h2), true)
  check('clean fixture clean exit', index.mark_exit(h2, 0, 0), true)
  index.release(h2)
  check('clean owner state', index.generation_owner(root, h2.generation).state, 'exited_clean')
  check('clean metadata clean_exit true', index.metadata(root).clean_exit, true)

  -- Missing clean_exit in metadata or per-generation owner is conservatively rejected.
  local md = index.metadata(root)
  md.clean_exit = nil
  write_file(index.metadata_path(root), { vim.json.encode(md) })
  local h3 = index.acquire(root, opts)
  check('missing metadata clean_exit rejected', h3 and h3.cache_hit, false)
  check('missing metadata clean_exit reason', h3 and h3.reason, 'writer exit not confirmed')
  check('missing metadata clean_exit gets new generation', h3 and h3.cache_dir ~= h2.cache_dir, true)
  check('missing metadata clean fixture set writer', index.set_writer(h3, DEAD_WRITER_PID), true)
  check('missing metadata clean fixture ready', index.mark_ready(h3), true)
  check('missing metadata clean fixture exit', index.mark_exit(h3, 0, 0), true)
  index.release(h3)
  local owner3 = index.generation_owner(root, h3.generation)
  owner3.clean_exit = nil
  write_file(index.owner_path(root, h3.generation), { vim.json.encode(owner3) })
  local h4 = index.acquire(root, opts)
  check('missing owner clean_exit rejected', h4 and h4.cache_hit, false)
  check('missing owner clean_exit reason', h4 and h4.reason, 'writer exit not confirmed')
  check('missing owner clean_exit gets new generation', h4 and h4.cache_dir ~= h3.cache_dir, true)
  check('clean recovery set writer', index.set_writer(h4, DEAD_WRITER_PID), true)
  check('clean recovery mark ready', index.mark_ready(h4), true)
  check('clean recovery clean exit', index.mark_exit(h4, 0, 0), true)
  index.release(h4)
  local h5 = index.acquire(root, opts)
  check('clean exit preserves warm reuse', h5 and h5.cache_hit, true)
  check('clean exit warm reason', h5 and h5.reason, 'cache reused')
  check('clean exit warm reuses generation', h5 and h5.cache_dir, h4.cache_dir)
  check('warm reacquire in progress', index.metadata(root).ready, false)
  check('warm reacquire clean_exit reset', index.metadata(root).clean_exit, false)
  index.release(h5)
end

local function test_clear_ownership_refuses_live_writers()
  use_cache_env('clear-ownership')
  local root = make_project('index-clear-ownership-project')
  local opts = { netbeans_version = '32.0.1', launcher = '/fake/nbcode' }
  local live_proc = vim.system({ 'sleep', '30' })
  local live_pid = live_proc.pid
  check('clear ownership live writer pid', type(live_pid), 'number')
  local h_old = index.acquire(root, opts)
  check('clear ownership old acquire', type(h_old), 'table')
  check('clear ownership old set live writer', index.set_writer(h_old, live_pid), true)
  check('clear ownership old ready', index.mark_ready(h_old), true)
  local old_sentinel = vim.fs.joinpath(h_old.cache_dir, 'old-live.dat')
  write_file(old_sentinel, { 'old-live' })
  index.release(h_old)

  -- Successor generation is published while the old orphan writer stays live.
  local h_new = index.acquire(root, opts)
  check('successor sees live old writer and stays cold', h_new and h_new.cache_hit, false)
  check('successor reason old writer live', h_new and h_new.reason, 'previous writer still running')
  check('successor generation distinct', h_new and h_new.cache_dir ~= h_old.cache_dir, true)
  check('successor old generation retained', vim.fn.isdirectory(h_old.cache_dir), 1)
  check('successor old owner sidecar retained', vim.fn.filereadable(index.owner_path(root, h_old.generation)), 1)
  check('successor metadata points new generation', index.metadata(root).generation, h_new.generation)
  check('successor set writer', index.set_writer(h_new, DEAD_WRITER_PID), true)
  check('successor mark ready', index.mark_ready(h_new), true)
  check('successor clean exit', index.mark_exit(h_new, 0, 0), true)
  local new_sentinel = vim.fs.joinpath(h_new.cache_dir, 'new-sentinel.dat')
  write_file(new_sentinel, { 'new' })
  index.release(h_new)

  -- Targeted clear refuses live old writer even though metadata points successor.
  local ok_clear, err_clear = index.clear(root)
  check('targeted clear refuses live old generation', ok_clear, nil)
  check(
    'targeted clear error names live writer',
    type(err_clear) == 'string' and (err_clear:find('still running', 1, true) ~= nil or err_clear:find('writer', 1, true) ~= nil),
    true
  )
  check('targeted clear preserves old generation', vim.fn.filereadable(old_sentinel), 1)
  check('targeted clear preserves successor generation', vim.fn.filereadable(new_sentinel), 1)
  check('targeted clear preserves metadata', index.metadata(root) ~= nil, true)
  local ok_clear2, err_clear2 = index.clear(root)
  check('targeted clear refusal released lock', ok_clear2, nil)
  check('targeted clear retry not busy', type(err_clear2) == 'string' and not err_clear2:find('in use', 1, true), true)

  -- Even metadata recovery/loss cannot lose per-generation ownership.
  os.remove(index.metadata_path(root))
  local ok_clear_missing_meta, err_missing_meta = index.clear(root)
  check('targeted clear refuses live generation without metadata', ok_clear_missing_meta, nil)
  check(
    'targeted clear missing metadata still reports writer',
    type(err_missing_meta) == 'string' and err_missing_meta:find('writer', 1, true) ~= nil,
    true
  )
  check('targeted clear missing metadata preserves old generation', vim.fn.filereadable(old_sentinel), 1)
  check('targeted clear missing metadata preserves successor', vim.fn.filereadable(new_sentinel), 1)

  -- clear_all refuses/skips the project and does not remove either generation.
  local all_refuse = index.clear_all()
  check('clear_all refuses project with live old writer', all_refuse.cleared, 0)
  check('clear_all reports project skipped', #all_refuse.skipped, 1)
  check('clear_all skipped project path', all_refuse.skipped[1], index.project_dir(root))
  check('clear_all preserves old generation', vim.fn.filereadable(old_sentinel), 1)
  check('clear_all preserves successor generation', vim.fn.filereadable(new_sentinel), 1)

  live_proc:kill('sigkill')
  live_proc:wait()
  vim.wait(2000, function()
    return vim.uv.kill(live_pid, 0) ~= 0
  end, 20)
  local ok_clear_dead, cleared_dead = index.clear(root)
  check('targeted clear succeeds after live writer dies', ok_clear_dead, true)
  check('targeted clear after death clears project', cleared_dead and cleared_dead.cleared, true)
  check('targeted clear after death removes old generation', vim.fn.isdirectory(h_old.cache_dir), 0)
  check('targeted clear after death removes successor', vim.fn.isdirectory(h_new.cache_dir), 0)
  check('targeted clear after death removes old owner', vim.fn.filereadable(index.owner_path(root, h_old.generation)), 0)

  -- clear_all after editor death also refuses until writer dies.
  local root2 = make_project('index-clear-ownership-project-two')
  local live_proc2 = vim.system({ 'sleep', '30' })
  local live_pid2 = live_proc2.pid
  local old2 = index.acquire(root2, opts)
  index.set_writer(old2, live_pid2)
  index.mark_ready(old2)
  local old2_sentinel = vim.fs.joinpath(old2.cache_dir, 'old2.dat')
  write_file(old2_sentinel, { 'old2' })
  index.release(old2)
  local new2 = index.acquire(root2, opts)
  index.set_writer(new2, DEAD_WRITER_PID)
  index.mark_ready(new2)
  index.mark_exit(new2, 0, 0)
  local new2_sentinel = vim.fs.joinpath(new2.cache_dir, 'new2.dat')
  write_file(new2_sentinel, { 'new2' })
  index.release(new2)
  local all2_refuse = index.clear_all()
  check('clear_all second project refuses live writer', all2_refuse.cleared, 0)
  check('clear_all second project skipped', #all2_refuse.skipped, 1)
  check('clear_all second project preserves old', vim.fn.filereadable(old2_sentinel), 1)
  check('clear_all second project preserves new', vim.fn.filereadable(new2_sentinel), 1)
  live_proc2:kill('sigkill')
  live_proc2:wait()
  vim.wait(2000, function()
    return vim.uv.kill(live_pid2, 0) ~= 0
  end, 20)
  local all2_ok = index.clear_all()
  check('clear_all succeeds after live writer dies', all2_ok.cleared, 1)
  check('clear_all after death no skipped', #all2_ok.skipped, 0)
  check('clear_all after death removes old', vim.fn.isdirectory(old2.cache_dir), 0)
  check('clear_all after death removes new', vim.fn.isdirectory(new2.cache_dir), 0)

  -- Missing or unconfirmed ownership blocks clear; confirmed dead allows it.
  local root3 = make_project('index-clear-ownership-project-three')
  local h3 = index.acquire(root3, opts)
  write_file(vim.fs.joinpath(h3.cache_dir, 'payload.dat'), { 'payload' })
  local gen3 = h3.generation
  local cache3 = h3.cache_dir
  -- Simulate crash leaving an unconfirmed starting owner record.
  index.release(h3)
  local owner3 = index.generation_owner(root3, gen3)
  owner3.state = 'starting'
  owner3.writer_pid = nil
  owner3.clean_exit = false
  write_file(index.owner_path(root3, gen3), { vim.json.encode(owner3) })
  local ok_unconfirmed, err_unconfirmed = index.clear(root3)
  check('clear refuses unconfirmed writer', ok_unconfirmed, nil)
  check(
    'clear unconfirmed error names unconfirmed',
    type(err_unconfirmed) == 'string' and err_unconfirmed:find('unconfirmed', 1, true) ~= nil,
    true
  )
  check('clear unconfirmed preserves payload', vim.fn.isdirectory(cache3), 1)
  os.remove(index.owner_path(root3, gen3))
  local ok_missing_owner, err_missing_owner = index.clear(root3)
  check('clear refuses missing owner record', ok_missing_owner, nil)
  check(
    'clear missing owner error names ownership',
    type(err_missing_owner) == 'string' and err_missing_owner:find('ownership', 1, true) ~= nil,
    true
  )
  write_file(index.owner_path(root3, gen3), {
    vim.json.encode({
      schema = 1,
      generation = gen3,
      writer_pid = DEAD_WRITER_PID,
      clean_exit = false,
      state = 'exited_unclean',
    }),
  })
  local ok_confirmed, cleared_confirmed = index.clear(root3)
  check('clear allows confirmed dead writer', ok_confirmed, true)
  check('clear confirmed removes payload', vim.fn.isdirectory(cache3), 0)
  check('clear confirmed reports cleared', cleared_confirmed and cleared_confirmed.cleared, true)
end

local function test_abrupt_writer_exit_after_indexing()
  use_cache_env('abrupt-exit')
  local jdk = make_fake_jdk('index-abrupt-exit-jdk21')
  local project = make_project('index-abrupt-exit-project')
  local log_path = vim.fs.joinpath(tmp, 'index-abrupt-exit.log')
  local server_script = vim.fs.joinpath(tmp, 'index_abrupt_exit_lsp.lua')
  make_fake_server(server_script, log_path)
  local launcher = vim.fs.joinpath(tmp, 'index-abrupt-exit-launcher')
  make_fake_launcher(launcher, server_script)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local bufs = {}
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
  local ready1, client1 = wait_for_client(log_path, 1)
  check('abrupt fixture first launch initializes', ready1 and client1 ~= nil, true)
  check('abrupt fixture first launch indexed ready', wait_cache_ready(project), true)
  local session1 = client1 and state.for_client(client1.id)
  local sentinel1 = vim.fs.joinpath(session1.cache_dir, 'abrupt-indexed.dat')
  write_file(sentinel1, { 'indexed-then-killed' })
  local md1 = index.metadata(project)
  check('abrupt fixture ready recorded', md1.ready, true)
  check('abrupt fixture clean exit not yet recorded', md1.clean_exit, false)
  local writer_pid = md1.writer_pid
  check('abrupt fixture writer pid recorded', type(writer_pid), 'number')
  local client1_id = client1.id
  vim.uv.kill(writer_pid, 9)
  local writer_gone = vim.wait(4000, function()
    return vim.lsp.get_client_by_id(client1_id) == nil
  end, 20)
  check('abrupt writer kill cleans up client', writer_gone, true)
  check('abrupt writer kill leaves ready true', index.metadata(project).ready, true)
  check('abrupt writer kill records unclean exit', index.metadata(project).clean_exit, false)
  local owner1 = index.generation_owner(project, md1.generation)
  check('abrupt writer kill owner unclean state', owner1 and owner1.state, 'exited_unclean')
  check('abrupt writer kill owner clean_exit false', owner1 and owner1.clean_exit, false)

  open_java(bufs, vim.fs.joinpath(project, 'src', 'Second.java'))
  local ready2, client2 = wait_for_client(log_path, 2)
  check('post-abrupt launch initializes', ready2 and client2 ~= nil, true)
  check('post-abrupt launch indexes ready', wait_cache_ready(project), true)
  local session2 = client2 and state.for_client(client2.id)
  check('abrupt exit after indexing rejects warm cache', session2 and session2.cache_hit, false)
  check('abrupt exit after indexing reason', session2 and session2.index_reason, 'writer exit not confirmed')
  check('abrupt exit gets new generation', session2 and session2.cache_dir ~= session1.cache_dir, true)
  check(
    'abrupt exit old sentinel not reused',
    session2 and vim.fn.filereadable(vim.fs.joinpath(session2.cache_dir, 'abrupt-indexed.dat')),
    0
  )
  check('post-abrupt clean stop succeeds', stop_all_clients(), true)
  check('post-abrupt clean exit recorded', index.metadata(project).clean_exit, true)
  check(
    'post-abrupt owner clean state',
    index.generation_owner(project, session2.generation).state,
    'exited_clean'
  )

  open_java(bufs, vim.fs.joinpath(project, 'src', 'Third.java'))
  local ready3, client3 = wait_for_client(log_path, 3)
  check('clean reopen initializes', ready3 and client3 ~= nil, true)
  check('clean reopen indexes ready', wait_cache_ready(project), true)
  local session3 = client3 and state.for_client(client3.id)
  check('clean reopen preserves warm cache', session3 and session3.cache_hit, true)
  check('clean reopen reason reused', session3 and session3.index_reason, 'cache reused')
  check('clean reopen same generation', session3 and session3.cache_dir, session2.cache_dir)
  check('clean reopen opens increments', index.metadata(project).opens, 2)
  stop_all_clients()
  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

local function test_user_handler_override_observes_completion()
  use_cache_env('handler-override')
  local jdk = make_fake_jdk('index-handler-override-jdk21')
  local project = make_project('index-handler-override-project')
  local log_path = vim.fs.joinpath(tmp, 'index-handler-override.log')
  local server_script = vim.fs.joinpath(tmp, 'index_handler_override_lsp.lua')
  make_fake_server(server_script, log_path, { completion_method = 'window/showMessage' })
  local launcher = vim.fs.joinpath(tmp, 'index-handler-override-launcher')
  make_fake_launcher(launcher, server_script)
  local calls = {}
  local user_handler = function(err, params, ctx, config)
    calls[#calls + 1] = { err = err, params = params, ctx = ctx, config = config }
    return 'user-handler-result', 42
  end
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
    lsp = {
      handlers = {
        ['window/showMessage'] = user_handler,
      },
    },
  })
  local bufs = {}
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
  local ready1, client1 = wait_for_client(log_path, 1)
  check('handler override first launch initializes', ready1 and client1 ~= nil, true)
  check('handler override still publishes ready cache', wait_cache_ready(project), true)
  check('user showMessage handler called', #calls >= 1, true)
  check('user handler received completion message', calls[1] and calls[1].params and calls[1].params.message, 'Indexing completed.')
  check('user handler received client context', calls[1] and calls[1].ctx and calls[1].ctx.client_id, client1.id)

  -- Wrapper preserves user handler return values, arguments and extra config.
  local resolved = vim.lsp.config['netbeans']
  local wrapped = resolved.handlers['window/showMessage']
  check('user handler is wrapped not discarded', type(wrapped), 'function')
  local direct_params = { type = 3, message = 'ordinary user message' }
  local direct_ctx = { client_id = client1.id, method = 'window/showMessage' }
  local direct_config = { sentinel = true }
  local before = #calls
  local r1, r2 = wrapped(nil, direct_params, direct_ctx, direct_config)
  check('wrapped handler preserves first return', r1, 'user-handler-result')
  check('wrapped handler preserves second return', r2, 42)
  check('wrapped handler calls user handler once', #calls, before + 1)
  check('wrapped handler preserves params identity', calls[#calls].params, direct_params)
  check('wrapped handler preserves ctx identity', calls[#calls].ctx, direct_ctx)
  check('wrapped handler preserves extra config', calls[#calls].config, direct_config)

  check('handler override clean stop succeeds', stop_all_clients(), true)
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Second.java'))
  local ready2, client2 = wait_for_client(log_path, 2)
  check('handler override warm reopen initializes', ready2 and client2 ~= nil, true)
  check('handler override warm reopen ready', wait_cache_ready(project), true)
  local session2 = client2 and state.for_client(client2.id)
  check('handler override warm reopen cache hit', session2 and session2.cache_hit, true)
  check('handler override warm reopen reason', session2 and session2.index_reason, 'cache reused')
  check('handler override warm reopen opens increments', index.metadata(project).opens, 2)
  check('user handler called on warm completion too', #calls >= before + 2, true)
  stop_all_clients()
  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

local function test_repo_root()
  return vim.fs.dirname(
    vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')))
  )
end

local function subprocess_env(extra)
  local env = vim.fn.environ()
  env.HOME = vim.env.HOME
  env.XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME
  env.XDG_DATA_HOME = vim.env.XDG_DATA_HOME
  env.XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME
  for key, value in pairs(extra or {}) do
    env[key] = value
  end
  return env
end

local function test_nondetached_launcher_child_falls_back_isolated()
  use_cache_env('nondetached')
  local jdk = make_fake_jdk('index-nondetached-jdk21')
  local project = make_project('index-nondetached-project')
  local child_log = vim.fs.joinpath(tmp, 'index-nondetached-child.log')
  local child_server = vim.fs.joinpath(tmp, 'index_nondetached_child_lsp.lua')
  make_fake_server(child_server, child_log, { stay_alive_after_eof = true })
  local child_cmd = vim.fs.joinpath(tmp, 'index-nondetached-child.sh')
  write_file(child_cmd, {
    '#!/bin/sh',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. child_server .. '"',
  })
  vim.fn.setfperm(child_cmd, 'rwxr-xr-x')
  local launcher = vim.fs.joinpath(tmp, 'index-nondetached-launcher.sh')
  write_file(launcher, {
    '#!/bin/sh',
    -- Preserve the LSP input before the shell redirects background stdin.
    'exec 3<&0',
    '"' .. child_cmd .. '" "$@" <&3 3<&- &',
    'exec 3<&-',
    'child=$!',
    'printf "%s\\n%s\\n" "$$" "$child" > "$NB_CHILD_PID_FILE"',
    'wait "$child"',
  })
  vim.fn.setfperm(launcher, 'rwxr-xr-x')

  -- Pre-seed an unrelated persistent generation for this project; the
  -- non-detached launch must not acquire, overwrite or clear through it.
  local persistent = index.acquire(project, { launcher = launcher })
  check('nondetached fixture persistent acquire', type(persistent), 'table')
  check('nondetached fixture set writer', index.set_writer(persistent, DEAD_WRITER_PID), true)
  check('nondetached fixture mark ready', index.mark_ready(persistent), true)
  check('nondetached fixture clean exit', index.mark_exit(persistent, 0, 0), true)
  local sentinel = vim.fs.joinpath(persistent.cache_dir, 'persistent-sentinel.dat')
  write_file(sentinel, { 'persistent' })
  local persistent_gen = persistent.generation
  local persistent_cache = persistent.cache_dir
  local metadata_before = index.metadata(project)
  index.release(persistent)

  local worker_info = vim.fs.joinpath(tmp, 'index-nondetached-worker-info.json')
  local pid_file = vim.fs.joinpath(tmp, 'index-nondetached-child.pid')
  local worker_script = vim.fs.joinpath(tmp, 'index_nondetached_worker.lua')
  write_file(worker_script, {
    "local plugin = require('netbeans_lsp')",
    "local state = require('netbeans_lsp.state')",
    "local project = os.getenv('NB_CHILD_PROJECT')",
    'plugin.setup({',
    "  profile = 'core',",
    "  launcher = os.getenv('NB_CHILD_LAUNCHER'),",
    "  jdk_home = os.getenv('NB_CHILD_JDK'),",
    '  progress = false,',
    '  activation = { trust = false },',
    '  index = { enabled = true },',
    '  lsp = { detached = false },',
    '})',
    'local buf = vim.api.nvim_create_buf(true, false)',
    "vim.api.nvim_buf_set_name(buf, project .. '/src/Main.java')",
    "vim.api.nvim_buf_call(buf, function() vim.cmd('noautocmd setlocal filetype=java') end)",
    "vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })",
    'local ready = vim.wait(15000, function()',
    "  return #vim.lsp.get_clients({ name = 'netbeans' }) == 1",
    'end, 20)',
    "local client = vim.lsp.get_clients({ name = 'netbeans' })[1]",
    'local session = client and state.for_client(client.id) or nil',
    'local info = {',
    '  found = ready and client ~= nil and session ~= nil,',
    "  mode = session and session.index_mode or nil,",
    "  reason = session and session.index_reason or nil,",
    "  cache_dir = session and session.cache_dir or nil,",
    "  cache_link = session and session.cache_link or nil,",
    "  userdir = session and session.userdir or nil,",
    '}',
    "vim.fn.writefile({ vim.json.encode(info) }, os.getenv('NB_CHILD_INFO'))",
    'vim.wait(120000, function() return false end, 100)',
  })
  local worker_proc = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. test_repo_root(),
    '-l',
    worker_script,
  }, {
    text = true,
    env = subprocess_env({
      NB_CHILD_PROJECT = project,
      NB_CHILD_LAUNCHER = launcher,
      NB_CHILD_JDK = jdk,
      NB_CHILD_INFO = worker_info,
      NB_CHILD_PID_FILE = pid_file,
    }),
  })
  local info_ok = vim.wait(20000, function()
    return vim.fn.filereadable(worker_info) == 1
  end, 20)
  check('nondetached worker produced info', info_ok, true)
  local ok_info, info = pcall(vim.json.decode, read_text(worker_info) or '{}')
  check('nondetached worker info JSON', ok_info, true)
  check('nondetached worker started launcher-child server', info and info.found, true)
  check('nondetached session isolated mode', info and info.mode, 'isolated')
  check(
    'nondetached session reason names detached fallback',
    info and type(info.reason) == 'string' and info.reason:find('non-detached', 1, true) ~= nil,
    true
  )
  check('nondetached session has no persistent symlink', info and info.cache_link, nil)
  check('nondetached session has no persistent cache dir', info and info.cache_dir, nil)
  check('nondetached launch leaves persistent sentinel', vim.fn.filereadable(sentinel), 1)
  check('nondetached launch leaves persistent metadata', index.metadata(project).opens, metadata_before.opens)
  check('nondetached launch leaves persistent generation', index.metadata(project).generation, persistent_gen)
  check('nondetached launch leaves persistent clean_exit', index.metadata(project).clean_exit, true)
  vim.wait(100, function()
    return vim.fn.filereadable(pid_file) == 1
  end, 20)
  local pid_lines = vim.fn.readfile(pid_file)
  local launcher_pid = tonumber(pid_lines[1] or '')
  local child_pid = tonumber(pid_lines[2] or '')
  check('nondetached launcher pid recorded', type(launcher_pid), 'number')
  check('nondetached child pid recorded', type(child_pid), 'number')
  check('nondetached launcher and child differ', launcher_pid ~= child_pid, true)
  check('nondetached actual writer alive', child_pid and vim.uv.kill(child_pid, 0) == 0, true)

  worker_proc:kill('sigkill')
  worker_proc:wait()
  vim.uv.kill(launcher_pid, 9)
  vim.wait(2000, function()
    return vim.uv.kill(launcher_pid, 0) ~= 0
  end, 20)
  check('nondetached launcher gone after editor killed', vim.uv.kill(launcher_pid, 0) ~= 0, true)
  check('nondetached child writer still alive', vim.uv.kill(child_pid, 0) == 0, true)
  check('nondetached isolated session userdir remains', info and info.userdir and vim.fn.isdirectory(info.userdir) == 1, true)

  -- Clearing persistent caches cannot affect the live non-detached writer,
  -- which only ever wrote into its isolated session userdir.
  local clear_ok, clear_result = index.clear(project)
  check('clear succeeds for unused persistent cache', clear_ok, true)
  check('clear removes unused persistent sentinel', vim.fn.filereadable(sentinel), 0)
  check('clear removes unused persistent generation', vim.fn.isdirectory(persistent_cache), 0)
  check('clear reports cleared unused persistent cache', clear_result and clear_result.cleared, true)
  check('nondetached child writer survives clear', vim.uv.kill(child_pid, 0) == 0, true)
  vim.uv.kill(child_pid, 9)
  vim.wait(2000, function()
    return vim.uv.kill(child_pid, 0) ~= 0
  end, 20)
end

local function test_early_completion_before_initialize()
  use_cache_env('early-completion')
  local jdk = make_fake_jdk('index-early-completion-jdk21')
  local project = make_project('index-early-completion-project')
  local log_path = vim.fs.joinpath(tmp, 'index-early-completion.log')
  local server_script = vim.fs.joinpath(tmp, 'index_early_completion_lsp.lua')
  make_fake_server(server_script, log_path, {
    completion_method = 'window/showMessage',
    completion_before_initialize_response = true,
  })
  local launcher = vim.fs.joinpath(tmp, 'index-early-completion-launcher')
  make_fake_launcher(launcher, server_script)
  local calls = {}
  local user_handler = function(err, params, ctx, config)
    calls[#calls + 1] = { err = err, params = params, ctx = ctx, config = config }
    return 'early-result', 7
  end
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
    lsp = {
      handlers = {
        ['window/showMessage'] = user_handler,
      },
    },
  })
  local bufs = {}
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
  local ready1, client1 = wait_for_client(log_path, 1)
  check('early completion client initializes', ready1 and client1 ~= nil, true)
  check('early completion publishes ready cache', wait_cache_ready(project), true)
  local md1 = index.metadata(project)
  check('early completion metadata ready true', md1 and md1.ready, true)
  check('early completion metadata writer recorded', md1 and type(md1.writer_pid), 'number')
  check('early completion user handler called', #calls >= 1, true)
  check('early completion user handler message', calls[1] and calls[1].params and calls[1].params.message, 'Indexing completed.')
  check('early completion user handler context client id', calls[1] and calls[1].ctx and calls[1].ctx.client_id, client1.id)
  local wrapped = vim.lsp.config['netbeans'].handlers['window/showMessage']
  local before = #calls
  local early_params = { type = 3, message = 'ordinary later message' }
  local early_ctx = { client_id = client1.id }
  local early_cfg = { extra = 'kept' }
  local r1, r2 = wrapped(nil, early_params, early_ctx, early_cfg)
  check('early handler wrapper preserves return', r1, 'early-result')
  check('early handler wrapper preserves second return', r2, 7)
  check('early handler wrapper calls user handler', #calls, before + 1)
  check('early handler wrapper preserves params', calls[#calls].params, early_params)
  check('early handler wrapper preserves config', calls[#calls].config, early_cfg)
  check('early completion clean stop', stop_all_clients(), true)
  check('early completion clean exit recorded', index.metadata(project).clean_exit, true)
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Second.java'))
  local ready2, client2 = wait_for_client(log_path, 2)
  check('early completion warm reopen initializes', ready2 and client2 ~= nil, true)
  check('early completion warm reopen ready', wait_cache_ready(project), true)
  local session2 = client2 and state.for_client(client2.id)
  check('early completion warm reopen cache hit', session2 and session2.cache_hit, true)
  check('early completion warm reopen reason', session2 and session2.index_reason, 'cache reused')
  check('early completion warm reopen opens 2', index.metadata(project).opens, 2)
  stop_all_clients()
  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

local function start_cache_lock_worker(root, name)
  local ready = vim.fs.joinpath(tmp, name .. '-lock-ready')
  local release = vim.fs.joinpath(tmp, name .. '-lock-release')
  local done = vim.fs.joinpath(tmp, name .. '-lock-done')
  local script = vim.fs.joinpath(tmp, name .. '-lock-worker.lua')
  write_file(script, {
    "local index = require('netbeans_lsp.index')",
    "local handle, err = index.acquire(os.getenv('NB_LOCK_ROOT'), { netbeans_version = '32.0.1', launcher = '/fake/nbcode' })",
    'if not handle then',
    "  vim.fn.writefile({ 'ERR:' .. tostring(err) }, os.getenv('NB_LOCK_READY'))",
    "  vim.cmd('qa!')",
    '  return',
    'end',
    "local okw, errw = index.set_writer(handle, vim.uv.os_getpid())",
    'if not okw then',
    "  vim.fn.writefile({ 'ERRW:' .. tostring(errw) }, os.getenv('NB_LOCK_READY'))",
    "  vim.cmd('qa!')",
    '  return',
    'end',
    'index.mark_ready(handle)',
    "vim.fn.writefile({ 'READY' }, os.getenv('NB_LOCK_READY'))",
    "local release = os.getenv('NB_LOCK_RELEASE')",
    'vim.wait(30000, function()',
    '  return vim.fn.filereadable(release) == 1',
    'end, 20)',
    'index.release(handle)',
    "vim.fn.writefile({ 'DONE' }, os.getenv('NB_LOCK_DONE'))",
    "vim.cmd('qa!')",
  })
  local proc = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. test_repo_root(),
    '-l',
    script,
  }, {
    text = true,
    env = subprocess_env({
      NB_LOCK_ROOT = root,
      NB_LOCK_READY = ready,
      NB_LOCK_RELEASE = release,
      NB_LOCK_DONE = done,
    }),
  })
  local ok = vim.wait(5000, function()
    return vim.fn.filereadable(ready) == 1
  end, 20)
  local text = read_text(ready) or ''
  return {
    proc = proc,
    ready = ready,
    release = release,
    done = done,
    ready_ok = ok and text:find('READY', 1, true) ~= nil,
  }
end

local function finish_cache_lock_worker(worker)
  write_file(worker.release, { 'release' })
  local result = worker.proc:wait()
  return result.code, vim.fn.filereadable(worker.done) == 1
end

local function install_fake_mv(name, lines)
  local bin = touch_dir(vim.fs.joinpath(tmp, name .. '-bin'))
  local mv = vim.fs.joinpath(bin, 'mv')
  write_file(mv, lines)
  vim.fn.setfperm(mv, 'rwxr-xr-x')
  return bin
end

local function force_pid_fallback()
  local original = vim.lsp.rpc.start
  vim.lsp.rpc.start = function(cmd, dispatchers, opts)
    local rpc = original(cmd, dispatchers, opts)
    if type(rpc) ~= 'table' then
      return rpc
    end
    local proxy = {}
    for _, method in ipairs({ 'request', 'notify', 'is_closing', 'terminate' }) do
      if type(rpc[method]) == 'function' then
        proxy[method] = function(...)
          return rpc[method](...)
        end
      end
    end
    return proxy
  end
  return function()
    vim.lsp.rpc.start = original
  end
end

local function test_pidfile_records_and_async_watch()
  local dir = touch_dir(vim.fs.joinpath(tmp, 'pidfile-records'))
  check('pidfile parse complete newline', pidfile.parse('4321\n'), 4321)
  check('pidfile parse complete padded', pidfile.parse(' 4321 '), 4321)
  check('pidfile parse rejects suffix', pidfile.parse('123bad'), nil)
  check('pidfile parse rejects extra record', pidfile.parse('123\n456\n'), nil)
  check('pidfile parse rejects empty', pidfile.parse(''), nil)
  check('pidfile parse rejects zero', pidfile.parse('0\n'), nil)
  check('pidfile parse rejects negative', pidfile.parse('-5\n'), nil)
  check('pidfile read missing', pidfile.read(vim.fs.joinpath(dir, 'missing.pid')), nil)
  local malformed = vim.fs.joinpath(dir, 'malformed.pid')
  write_file(malformed, { '123bad' })
  check('pidfile read malformed', pidfile.read(malformed), nil)
  local valid = vim.fs.joinpath(dir, 'valid.pid')
  write_file(valid, { '4321' })
  check('pidfile read valid', pidfile.read(valid), 4321)

  local delayed = vim.fs.joinpath(dir, 'delayed.pid')
  local timer_fired = false
  local timer = vim.uv.new_timer()
  timer:start(10, 0, vim.schedule_wrap(function()
    timer_fired = true
  end))
  local found_pid
  local began = vim.uv.hrtime()
  local stop = pidfile.watch(delayed, {
    interval_ms = 5,
    timeout_ms = 1000,
    on_pid = function(pid)
      found_pid = pid
    end,
  })
  local call_ms = (vim.uv.hrtime() - began) / 1e6
  check('pidfile watch missing returns promptly', call_ms < 100, true)
  local responsive = vim.wait(80, function()
    return timer_fired
  end, 5)
  check('pidfile watch missing keeps editor responsive', responsive and timer_fired, true)
  check('pidfile watch pending before publication', found_pid, nil)
  write_file(delayed, { '123bad' })
  vim.wait(50, function()
    return found_pid ~= nil
  end, 5)
  check('pidfile watch rejects malformed delayed record', found_pid, nil)
  write_file(delayed, { '9876' })
  local found = vim.wait(1000, function()
    return found_pid == 9876
  end, 5)
  check('pidfile watch accepts delayed complete record', found, true)
  stop()
  pcall(timer.stop, timer)
  pcall(timer.close, timer)

  local missing = vim.fs.joinpath(dir, 'never.pid')
  local timed_out = false
  local timeout_began = vim.uv.hrtime()
  local stop_timeout = pidfile.watch(missing, {
    interval_ms = 5,
    timeout_ms = 40,
    on_pid = function() end,
    on_timeout = function()
      timed_out = true
    end,
  })
  local timeout_call_ms = (vim.uv.hrtime() - timeout_began) / 1e6
  check('pidfile watch timeout setup non-blocking', timeout_call_ms < 100, true)
  local timeout_ok = vim.wait(500, function()
    return timed_out
  end, 5)
  check('pidfile watch reports missing after timeout', timeout_ok and timed_out, true)
  stop_timeout()
end

local function test_pid_delayed_publication_fallback()
  use_cache_env('pid-delay')
  local jdk = make_fake_jdk('pid-delay-jdk21')
  local project = make_project('pid-delay-project')
  local log_path = vim.fs.joinpath(tmp, 'pid-delay.log')
  local server_script = vim.fs.joinpath(tmp, 'pid_delay_lsp.lua')
  make_fake_server(server_script, log_path, {
    completion_method = 'window/showMessage',
    completion_before_initialize_response = true,
  })
  local server_pid_file = vim.fs.joinpath(tmp, 'pid-delay-server.pid')
  local launcher = vim.fs.joinpath(tmp, 'pid-delay-launcher')
  write_file(launcher, {
    '#!/bin/sh',
    'printf "%s\\n" "$$" > "' .. server_pid_file .. '"',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(launcher, 'rwxr-xr-x')
  local real_mv = vim.fn.exepath('mv')
  local bin = install_fake_mv('pid-delay', {
    '#!/bin/sh',
    'sleep 0.3',
    'exec "' .. real_mv .. '" "$@"',
  })
  local restore_rpc = force_pid_fallback()
  local old_path = vim.env.PATH
  vim.env.PATH = bin .. ':' .. old_path
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local timer_ticks = 0
  local tick_timer = vim.uv.new_timer()
  tick_timer:start(10, 10, vim.schedule_wrap(function()
    timer_ticks = timer_ticks + 1
  end))
  local bufs = {}
  local began = vim.uv.hrtime()
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
  local launch_ms = (vim.uv.hrtime() - began) / 1e6
  check('delayed pid launch call returns before publication', launch_ms < 200, true)
  local ticked = vim.wait(100, function()
    return timer_ticks > 0
  end, 5)
  check('delayed pid publication keeps event loop responsive', ticked and timer_ticks > 0, true)
  check('delayed pid server waits for publication', log_line_count(log_path, 'start'), 0)
  local ready, client = wait_for_client(log_path, 1, 1, 8000)
  check('delayed pid client initializes', ready and client ~= nil, true)
  check('delayed pid publishes ready cache', wait_cache_ready(project), true)
  local md = index.metadata(project)
  local server_pid_lines = vim.fn.filereadable(server_pid_file) == 1 and vim.fn.readfile(server_pid_file) or {}
  local actual_pid = tonumber(server_pid_lines[1] or '')
  check('delayed pid metadata writer recorded', md and type(md.writer_pid), 'number')
  check('delayed pid metadata matches server pid', md and md.writer_pid, actual_pid)
  local session = client and state.for_client(client.id)
  check('delayed pid session persistent', session and session.index_mode, 'persistent')
  pcall(tick_timer.stop, tick_timer)
  pcall(tick_timer.close, tick_timer)
  stop_all_clients()
  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.env.PATH = old_path
  restore_rpc()
end

local function test_pid_failed_publication_refuses_start()
  use_cache_env('pid-fail')
  local jdk = make_fake_jdk('pid-fail-jdk21')
  local project = make_project('pid-fail-project')
  local log_path = vim.fs.joinpath(tmp, 'pid-fail.log')
  local server_script = vim.fs.joinpath(tmp, 'pid_fail_lsp.lua')
  make_fake_server(server_script, log_path)
  local started_marker = vim.fs.joinpath(tmp, 'pid-fail-server-started')
  local launcher = vim.fs.joinpath(tmp, 'pid-fail-launcher')
  write_file(launcher, {
    '#!/bin/sh',
    'printf started > "' .. started_marker .. '"',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
  })
  vim.fn.setfperm(launcher, 'rwxr-xr-x')
  local bin = install_fake_mv('pid-fail', {
    '#!/bin/sh',
    'exit 1',
  })
  local restore_rpc = force_pid_fallback()
  local old_path = vim.env.PATH
  vim.env.PATH = bin .. ':' .. old_path
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local buf = open_java({}, vim.fs.joinpath(project, 'src', 'Main.java'))
  local attempted = vim.wait(5000, function()
    return index.metadata(project) ~= nil
      and #vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }) == 0
  end, 20)
  check('failed pid publication exits client', attempted, true)
  vim.wait(200, function()
    return false
  end, 10)
  check('failed pid publication refuses server launch', vim.fn.filereadable(started_marker), 0)
  local md = index.metadata(project)
  check('failed pid publication leaves unready metadata', md and md.ready, false)
  check('failed pid publication leaves no writer pid', md and md.writer_pid, nil)
  local owner = md and index.generation_owner(project, md.generation)
  check(
    'failed pid publication leaves unconfirmed owner',
    owner ~= nil and owner.writer_pid == nil and owner.state ~= 'no_writer',
    true
  )
  local old_cache_dir = md and vim.fs.joinpath(index.project_dir(project), md.generation)
  local sentinel = old_cache_dir and vim.fs.joinpath(old_cache_dir, 'pid-fail-sentinel.dat')
  write_file(sentinel, { 'keep' })
  local ok_clear, err_clear = index.clear(project)
  check('failed pid publication cache clear refused', ok_clear, nil)
  check(
    'failed pid publication clear names unconfirmed',
    type(err_clear) == 'string' and err_clear:find('unconfirmed', 1, true) ~= nil,
    true
  )
  check('failed pid publication clear preserves sentinel', vim.fn.filereadable(sentinel), 1)
  local retry, err = index.acquire(project, { launcher = launcher })
  check('failed pid publication retry acquires', type(retry), 'table')
  check('failed pid publication retry no lock error', err, nil)
  check('failed pid publication retry cold', retry and retry.cache_hit, false)
  check('failed pid publication retry reason', retry and retry.reason, 'cache incomplete')
  check('failed pid publication retry new generation', retry and retry.generation ~= md.generation, true)
  check('failed pid publication old cache preserved', vim.fn.isdirectory(old_cache_dir), 1)
  index.release(retry)
  vim.api.nvim_buf_delete(buf, { force = true })
  stop_all_clients()
  vim.env.PATH = old_path
  restore_rpc()
end

local function test_pid_unpublished_live_writer_not_clearable_reusable()
  for _, kind in ipairs({ 'missing', 'malformed' }) do
    use_cache_env('pid-live-' .. kind)
    local jdk = make_fake_jdk('pid-live-' .. kind .. '-jdk21')
    local project = make_project('pid-live-' .. kind .. '-project')
    local log_path = vim.fs.joinpath(tmp, 'pid-live-' .. kind .. '.log')
    local server_script = vim.fs.joinpath(tmp, 'pid_live_' .. kind .. '_lsp.lua')
    make_fake_server(server_script, log_path)
    local server_pid_file = vim.fs.joinpath(tmp, 'pid-live-' .. kind .. '-server.pid')
    local launcher = vim.fs.joinpath(tmp, 'pid-live-' .. kind .. '-launcher')
    write_file(launcher, {
      '#!/bin/sh',
      'printf "%s\\n" "$$" > "' .. server_pid_file .. '"',
      'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "' .. server_script .. '"',
    })
    vim.fn.setfperm(launcher, 'rwxr-xr-x')
    local mv_lines = kind == 'missing'
        and {
          '#!/bin/sh',
          'exit 0',
        }
      or {
        '#!/bin/sh',
        'printf "%s\\n" "123bad" > "$3"',
        'exit 0',
      }
    local bin = install_fake_mv('pid-live-' .. kind, mv_lines)
    local restore_rpc = force_pid_fallback()
    local old_path = vim.env.PATH
    vim.env.PATH = bin .. ':' .. old_path
    local plugin = require('netbeans_lsp')
    plugin.setup({
      profile = 'core',
      launcher = launcher,
      jdk_home = jdk,
      progress = false,
      activation = { trust = false },
      index = { enabled = true },
    })
    local bufs = {}
    open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
    local ready, client = wait_for_client(log_path, 1)
    check('unpublished ' .. kind .. ' client initializes', ready and client ~= nil, true)
    local session = client and state.for_client(client.id)
    check('unpublished ' .. kind .. ' session persistent', session and session.index_mode, 'persistent')
    local md = index.metadata(project)
    check('unpublished ' .. kind .. ' writer remains unrecorded', md and md.writer_pid, nil)
    check('unpublished ' .. kind .. ' metadata not ready', md and md.ready, false)
    local owner = md and index.generation_owner(project, md.generation)
    check(
      'unpublished ' .. kind .. ' owner unconfirmed',
      owner and owner.writer_pid == nil and owner.state ~= 'no_writer',
      true
    )
    local server_pid = tonumber((vim.fn.readfile(server_pid_file)[1] or ''))
    check('unpublished ' .. kind .. ' server is live', server_pid and vim.uv.kill(server_pid, 0) == 0, true)
    local cache_dir = session and session.cache_dir
    local sentinel = cache_dir and vim.fs.joinpath(cache_dir, 'live-sentinel.dat')
    write_file(sentinel, { 'live' })
    index.release_session(session)
    local ok_clear, err_clear = index.clear(project)
    check('unpublished ' .. kind .. ' live writer blocks clear', ok_clear, nil)
    check(
      'unpublished ' .. kind .. ' clear error unconfirmed',
      type(err_clear) == 'string' and err_clear:find('unconfirmed', 1, true) ~= nil,
      true
    )
    check('unpublished ' .. kind .. ' live writer cache preserved', vim.fn.filereadable(sentinel), 1)
    local retry, retry_err = index.acquire(project, { launcher = launcher })
    check('unpublished ' .. kind .. ' successor acquires', type(retry), 'table')
    check('unpublished ' .. kind .. ' successor no error', retry_err, nil)
    check('unpublished ' .. kind .. ' successor cold', retry and retry.cache_hit, false)
    check('unpublished ' .. kind .. ' successor reason', retry and retry.reason, 'cache incomplete')
    check('unpublished ' .. kind .. ' successor new generation', retry and retry.cache_dir ~= cache_dir, true)
    check('unpublished ' .. kind .. ' old generation preserved', vim.fn.isdirectory(cache_dir), 1)
    index.release(retry)
    check('unpublished ' .. kind .. ' server still live after checks', server_pid and vim.uv.kill(server_pid, 0) == 0, true)
    vim.uv.kill(server_pid, 9)
    vim.wait(3000, function()
      return vim.uv.kill(server_pid, 0) ~= 0
    end, 20)
    stop_all_clients()
    for _, buf in ipairs(bufs) do
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    vim.env.PATH = old_path
    restore_rpc()
  end
end

local function test_orphan_writer_generation_isolation()
  use_cache_env('orphan-writer')
  local jdk = make_fake_jdk('index-orphan-jdk21')
  local project = make_project('index-orphan-project')
  local trigger = vim.fs.joinpath(tmp, 'index-orphan-trigger')
  local orphan_log = vim.fs.joinpath(tmp, 'index-orphan-worker.log')
  local orphan_server = vim.fs.joinpath(tmp, 'index_orphan_worker_lsp.lua')
  make_fake_server(orphan_server, orphan_log, { stay_alive_after_eof = true })
  local orphan_launcher = vim.fs.joinpath(tmp, 'index-orphan-shared-launcher')
  write_file(orphan_launcher, {
    '#!/bin/sh',
    'prev=""',
    'userdir=""',
    'for arg in "$@"; do',
    '  if [ "$prev" = "--userdir" ]; then userdir="$arg"; fi',
    '  prev="$arg"',
    'done',
    'if [ "$NB_ORPHAN_ENABLE_WATCH" = "1" ]; then',
    '  (',
    '    while [ ! -f "' .. trigger .. '" ]; do sleep 0.05; done',
    '    mkdir -p "$userdir/var/cache"',
    '    printf orphan-write > "$userdir/var/cache/orphan-write.dat"',
    '  ) >/dev/null 2>&1 &',
    'fi',
    'server="${NB_ORPHAN_SERVER:-' .. orphan_server .. '}"',
    'exec "' .. vim.v.progpath .. '" --headless -u NONE -l "$server"',
  })
  vim.fn.setfperm(orphan_launcher, 'rwxr-xr-x')
  local info_path = vim.fs.joinpath(tmp, 'index-orphan-info.json')
  local worker_script = vim.fs.joinpath(tmp, 'index_orphan_worker.lua')
  write_file(worker_script, {
    "local plugin = require('netbeans_lsp')",
    "local state = require('netbeans_lsp.state')",
    "local index = require('netbeans_lsp.index')",
    "local project = os.getenv('NB_ORPHAN_PROJECT')",
    'plugin.setup({',
    "  profile = 'core',",
    "  launcher = os.getenv('NB_ORPHAN_LAUNCHER'),",
    "  jdk_home = os.getenv('NB_ORPHAN_JDK'),",
    '  progress = false,',
    '  activation = { trust = false },',
    '  index = { enabled = true },',
    '})',
    'local buf = vim.api.nvim_create_buf(true, false)',
    "vim.api.nvim_buf_set_name(buf, project .. '/src/Main.java')",
    "vim.api.nvim_buf_call(buf, function() vim.cmd('noautocmd setlocal filetype=java') end)",
    "vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })",
    'local ready = vim.wait(12000, function()',
    "  local client = vim.lsp.get_clients({ name = 'netbeans' })[1]",
    '  if not client then return false end',
    '  local md = index.metadata(project)',
    '  return md ~= nil and md.ready == true and md.writer_pid ~= nil',
    'end, 20)',
    "local client = vim.lsp.get_clients({ name = 'netbeans' })[1]",
    'local session = client and state.for_client(client.id) or nil',
    'local md = index.metadata(project)',
    'local info = {',
    '  found = ready and client ~= nil and session ~= nil,',
    '  server_pid = md and md.writer_pid or nil,',
    '  cache_dir = session and session.cache_dir or nil,',
    '  userdir = session and session.userdir or nil,',
    '  cache_link = session and session.cache_link or nil,',
    '}',
    "vim.fn.writefile({ vim.json.encode(info) }, os.getenv('NB_ORPHAN_INFO'))",
    'if not ready then vim.cmd("qa!") end',
    'vim.wait(120000, function() return false end, 100)',
  })
  local worker_proc = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. test_repo_root(),
    '-l',
    worker_script,
  }, {
    text = true,
    env = subprocess_env({
      NB_ORPHAN_ENABLE_WATCH = '1',
      NB_ORPHAN_SERVER = orphan_server,
      NB_ORPHAN_LAUNCHER = orphan_launcher,
      NB_ORPHAN_JDK = jdk,
      NB_ORPHAN_PROJECT = project,
      NB_ORPHAN_INFO = info_path,
    }),
  })
  local worker_ready = vim.wait(15000, function()
    return vim.fn.filereadable(info_path) == 1
  end, 20)
  check('orphan worker produced info', worker_ready, true)
  local ok_info, info = pcall(vim.json.decode, read_text(info_path) or '{}')
  check('orphan worker info JSON', ok_info, true)
  check('orphan worker started persisted server', info and info.found, true)
  local old_server_pid = info and tonumber(info.server_pid) or nil
  local old_cache_dir = info and info.cache_dir or nil
  local old_userdir = info and info.userdir or nil
  check('orphan worker recorded server pid', type(old_server_pid), 'number')
  check('orphan worker metadata ready', index.metadata(project).ready, true)
  check('orphan server alive before editor kill', old_server_pid and vim.uv.kill(old_server_pid, 0) == 0, true)

  -- Hard-kill the first Neovim process while its detached server stays alive.
  worker_proc:kill('sigkill')
  local kill_result = worker_proc:wait()
  check('orphan worker Neovim killed', kill_result.signal == 9 or kill_result.code ~= 0, true)
  local server_still_alive = old_server_pid and vim.uv.kill(old_server_pid, 0) == 0
  check('orphan language server survives Neovim hard kill', server_still_alive, true)

  -- Second editor acquires the same project cache; it must not reuse or
  -- delete the live orphan's generation path.
  local parent_log = vim.fs.joinpath(tmp, 'index-orphan-parent.log')
  local parent_server = vim.fs.joinpath(tmp, 'index_orphan_parent_lsp.lua')
  make_fake_server(parent_server, parent_log)
  local plugin = require('netbeans_lsp')
  vim.env.NB_ORPHAN_SERVER = parent_server
  plugin.setup({
    profile = 'core',
    launcher = orphan_launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local bufs = {}
  local parent_buf = open_java(bufs, vim.fs.joinpath(project, 'src', 'Second.java'))
  local parent_ready, parent_client = wait_for_client(parent_log, 1)
  vim.env.NB_ORPHAN_SERVER = nil
  check('second editor starts with orphan writer alive', parent_ready and parent_client ~= nil, true)
  local parent_session = parent_client and state.for_client(parent_client.id)
  check('second editor gets persistent cache', parent_session and parent_session.index_mode, 'persistent')
  check('second editor did not warm-reuse orphan generation', parent_session and parent_session.cache_hit, false)
  check('second editor invalidates live-writer cache', parent_session and parent_session.index_reason, 'previous writer still running')
  check('second editor cache dir differs from orphan generation', parent_session and parent_session.cache_dir ~= old_cache_dir, true)
  check('orphan old generation remains on disk', old_cache_dir and vim.fn.isdirectory(old_cache_dir), 1)
  check(
    'old session symlink still points old generation',
    old_userdir and vim.uv.fs_readlink(vim.fs.joinpath(old_userdir, 'var', 'cache')),
    old_cache_dir
  )
  check(
    'new session symlink points new generation',
    parent_session and vim.uv.fs_readlink(parent_session.cache_link),
    parent_session and parent_session.cache_dir
  )
  local new_writer_pid = wait_cache_writer(project)
  check('new metadata records second server pid', type(new_writer_pid), 'number')
  check('new metadata pid differs from orphan pid', new_writer_pid ~= old_server_pid, true)

  -- Make the orphan fixture write through its old symlink after the second
  -- editor has acquired a new generation; it must only touch the old path.
  write_file(trigger, { 'write' })
  local orphan_wrote = vim.wait(5000, function()
    return vim.fn.filereadable(vim.fs.joinpath(old_cache_dir, 'orphan-write.dat')) == 1
  end, 20)
  check('orphan server writes old generation only', orphan_wrote, true)
  vim.wait(150)
  check(
    'orphan write absent from second editor cache',
    parent_session and vim.fn.filereadable(vim.fs.joinpath(parent_session.cache_dir, 'orphan-write.dat')),
    0
  )
  check('second editor client remains attached', parent_client and vim.lsp.buf_is_attached(parent_buf, parent_client.id), true)

  vim.uv.kill(old_server_pid, 9)
  vim.wait(3000, function()
    return vim.uv.kill(old_server_pid, 0) ~= 0
  end, 20)
  stop_all_clients()
  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

local function test_interrupted_indexing_lifecycle()
  use_cache_env('interrupted-indexing')
  local jdk = make_fake_jdk('index-interrupted-jdk21')
  local project = make_project('index-interrupted-project')
  local log_path = vim.fs.joinpath(tmp, 'index-interrupted.log')
  local server_script = vim.fs.joinpath(tmp, 'index_interrupted_lsp.lua')
  make_fake_server(server_script, log_path)
  local launcher = vim.fs.joinpath(tmp, 'index-interrupted-launcher')
  make_fake_launcher(launcher, server_script)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local saved_send_indexed = vim.env.NB_FAKE_SEND_INDEXED
  local bufs = {}

  -- Exit/crash after initialization but before indexing completion on first run.
  vim.env.NB_FAKE_SEND_INDEXED = '0'
  open_java(bufs, vim.fs.joinpath(project, 'src', 'One.java'))
  local ready1, client1 = wait_for_client(log_path, 1)
  check('initial interrupted client initializes', ready1 and client1 ~= nil, true)
  local initial_server_pid = wait_cache_writer(project)
  local md_initial = index.metadata(project)
  check('initial interrupted metadata in progress', md_initial and md_initial.ready, false)
  check('initial interrupted metadata writer recorded', type(initial_server_pid), 'number')
  local initial_cache = index.cache_dir(project)
  write_file(vim.fs.joinpath(initial_cache, 'interrupted-initial.dat'), { 'stale' })
  local client1_id = client1.id
  if initial_server_pid then
    vim.uv.kill(initial_server_pid, 9)
  end
  local force_gone = vim.wait(3000, function()
    return vim.lsp.get_client_by_id(client1_id) == nil
  end, 20)
  check('initial interrupted client crashed before indexing', force_gone, true)
  check('initial interrupted cache stays unready', index.metadata(project).ready, false)
  vim.env.NB_FAKE_SEND_INDEXED = '1'
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Two.java'))
  local ready2, client2 = wait_for_client(log_path, 2)
  check('post-interrupted launch initializes', ready2 and client2 ~= nil, true)
  check('post-interrupted launch indexes ready', wait_cache_ready(project), true)
  local session2 = client2 and state.for_client(client2.id)
  check('initial interrupted next launch cold', session2 and session2.cache_hit, false)
  check('initial interrupted next reason', session2 and session2.index_reason, 'cache incomplete')
  check('initial interrupted uses new generation', session2 and session2.cache_dir ~= initial_cache, true)
  check(
    'initial interrupted old sentinel not reused',
    session2 and vim.fn.filereadable(vim.fs.joinpath(session2.cache_dir, 'interrupted-initial.dat')),
    0
  )
  local warm_cache = session2 and session2.cache_dir
  write_file(vim.fs.joinpath(warm_cache, 'interrupted-warm.dat'), { 'warm-stale' })
  check('completed initial client stops', stop_all_clients(), true)
  check('completed initial cache ready before warm launch', index.metadata(project).ready, true)

  -- Warm launch interrupted after initialization but before indexing completion.
  vim.env.NB_FAKE_SEND_INDEXED = '0'
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Three.java'))
  local ready3, client3 = wait_for_client(log_path, 3)
  check('warm interrupted client initializes', ready3 and client3 ~= nil, true)
  local session3 = client3 and state.for_client(client3.id)
  check('warm interrupted is a cache hit', session3 and session3.cache_hit, true)
  check('warm interrupted reason reused', session3 and session3.index_reason, 'cache reused')
  check('warm launch same generation', session3 and session3.cache_dir, warm_cache)
  local warm_writer_pid = wait_cache_writer(project)
  local md_warm = index.metadata(project)
  check('warm launch marked in progress', md_warm and md_warm.ready, false)
  check('warm launch writer recorded', type(warm_writer_pid), 'number')
  check('warm interrupted client stops before indexing', stop_all_clients(), true)
  check('warm interrupted cache remains unready', index.metadata(project).ready, false)
  vim.env.NB_FAKE_SEND_INDEXED = '1'
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Four.java'))
  local ready4, client4 = wait_for_client(log_path, 4)
  check('post-warm-interrupted launch initializes', ready4 and client4 ~= nil, true)
  check('post-warm-interrupted indexes ready', wait_cache_ready(project), true)
  local session4 = client4 and state.for_client(client4.id)
  check('warm interrupted next launch cold', session4 and session4.cache_hit, false)
  check('warm interrupted next reason', session4 and session4.index_reason, 'cache incomplete')
  check('warm interrupted new generation', session4 and session4.cache_dir ~= warm_cache, true)
  check(
    'warm interrupted old sentinel not reused',
    session4 and vim.fn.filereadable(vim.fs.joinpath(session4.cache_dir, 'interrupted-warm.dat')),
    0
  )
  check('final interrupted test client stops', stop_all_clients(), true)
  vim.env.NB_FAKE_SEND_INDEXED = saved_send_indexed
  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

local function test_plugin_cache_failure_falls_back_isolated()
  use_cache_env('fallback-error')
  local jdk = make_fake_jdk('index-fallback-jdk21')
  local project = make_project('index-fallback-project')
  local log_path = vim.fs.joinpath(tmp, 'index-fallback.log')
  local server_script = vim.fs.joinpath(tmp, 'index_fallback_lsp.lua')
  make_fake_server(server_script, log_path)
  local launcher = vim.fs.joinpath(tmp, 'index-fallback-launcher')
  make_fake_launcher(launcher, server_script)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local bufs = {}
  open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
  local ready1, client1 = wait_for_client(log_path, 1)
  check('fallback fixture first launch ready', ready1 and wait_cache_ready(project), true)
  local old_cache = index.cache_dir(project)
  write_file(vim.fs.joinpath(old_cache, 'fallback-sentinel.dat'), { 'old' })
  check('fallback fixture stops', stop_all_clients(), true)
  vim.fn.setfperm(old_cache, 'r-xr-xr-x')
  write_file(vim.fs.joinpath(project, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion><artifactId>fallback-change</artifactId></project>',
  })
  local buf2 = open_java(bufs, vim.fs.joinpath(project, 'src', 'Second.java'))
  local ready2, client2 = wait_for_client(log_path, 2)
  check('cache failure still starts isolated server', ready2 and client2 ~= nil, true)
  local session2 = client2 and state.for_client(client2.id)
  check('cache failure falls back isolated', session2 and session2.index_mode, 'isolated')
  check(
    'cache failure preserves actual error reason',
    session2
      and type(session2.index_reason) == 'string'
      and session2.index_reason:find('could not remove', 1, true) ~= nil
      and not session2.index_reason:find('busy', 1, true),
    true
  )
  check('cache failure session has no persistent symlink', session2 and session2.cache_link, nil)
  check('cache failure client still attached', client2 and vim.lsp.buf_is_attached(buf2, client2.id), true)
  vim.fn.setfperm(old_cache, 'rwxr-xr-x')
  vim.fn.delete(old_cache, 'rf')
  stop_all_clients()
  for _, buf in ipairs(bufs) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

local function test_reload_commands_safe_behavior()
  use_cache_env('reload-commands')
  local jdk = make_fake_jdk('index-reload-commands-jdk21')
  local project = make_project('index-reload-commands-project')
  local other_project = make_project('index-reload-other-project')
  local log_path = vim.fs.joinpath(tmp, 'index-reload-commands.log')
  local server_script = vim.fs.joinpath(tmp, 'index_reload_commands_lsp.lua')
  make_fake_server(server_script, log_path)
  local launcher = vim.fs.joinpath(tmp, 'index-reload-commands-launcher')
  make_fake_launcher(launcher, server_script)
  local plugin = require('netbeans_lsp')
  plugin.setup({
    profile = 'core',
    launcher = launcher,
    jdk_home = jdk,
    progress = false,
    activation = { trust = false },
    index = { enabled = true },
  })
  local bufs = {}

  -- Another process owns the persistent cache; local client falls back
  -- isolated. :NbReload <path> must not stop that usable client on busy cache.
  local worker = start_cache_lock_worker(project, 'reload-busy')
  check('reload busy worker acquired cache', worker.ready_ok, true)
  local buf = open_java(bufs, vim.fs.joinpath(project, 'src', 'Main.java'))
  local ready1, client1 = wait_for_client(log_path, 1)
  check('reload busy local client starts', ready1 and client1 ~= nil, true)
  local session1 = client1 and state.for_client(client1.id)
  check('reload busy local client isolated', session1 and session1.index_mode, 'isolated')
  local busy_client_id = client1.id
  notifications = {}
  vim.cmd('NbReload ' .. vim.fn.fnameescape(project))
  check('reload busy keeps local client alive', vim.lsp.get_client_by_id(busy_client_id) ~= nil, true)
  check('reload busy still one local client', #vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }), 1)
  check('reload busy reports clear failure', last_notification_contains('could not clear persistent index cache'), true)
  check('reload busy client stays attached', vim.lsp.buf_is_attached(buf, busy_client_id), true)

  local worker_code, worker_done = finish_cache_lock_worker(worker)
  check('reload busy worker exits', worker_code, 0)
  check('reload busy worker finished', worker_done, true)

  -- Once the other process releases the cache, :NbReload succeeds and rebuilds.
  notifications = {}
  vim.cmd('NbReload ' .. vim.fn.fnameescape(project))
  local reloaded = vim.wait(8000, function()
    local clients = vim.lsp.get_clients({ name = 'netbeans' })
    return #clients == 1
      and clients[1].id ~= busy_client_id
      and log_line_count(log_path, 'start') >= 2
      and vim.lsp.buf_is_attached(buf, clients[1].id)
  end, 20)
  check('reload after busy clears and restarts local client', reloaded, true)
  check('reload after busy publishes ready cache', wait_cache_ready(project), true)
  local current_client = vim.lsp.get_clients({ name = 'netbeans' })[1]
  local current_session = current_client and state.for_client(current_client.id)
  check('reload after busy persistent mode', current_session and current_session.index_mode, 'persistent')
  check('reload after busy cold rebuild', current_session and current_session.cache_hit, false)
  check('reload after busy reason first run', current_session and current_session.index_reason, 'first run')

  -- :NbReload all reports caches skipped because another session holds them.
  local other_worker = start_cache_lock_worker(other_project, 'reload-all-other')
  check('reload all other worker acquired cache', other_worker.ready_ok, true)
  local before_all_id = current_client.id
  notifications = {}
  vim.cmd('NbReload all')
  local all_reloaded = vim.wait(8000, function()
    local clients = vim.lsp.get_clients({ name = 'netbeans' })
    return #clients == 1
      and clients[1].id ~= before_all_id
      and log_line_count(log_path, 'start') >= 3
      and vim.lsp.buf_is_attached(buf, clients[1].id)
  end, 20)
  check('reload all restarts local client', all_reloaded, true)
  check('reload all publishes ready cache', wait_cache_ready(project), true)
  check('reload all reports skipped active cache', last_notification_contains('skipped 1 persistent index cache'), true)
  local other_code, other_done = finish_cache_lock_worker(other_worker)
  check('reload all other worker exits', other_code, 0)
  check('reload all other worker finished', other_done, true)
  index.clear(other_project)

  -- If clearing fails after stopping a local persistent client, restore it.
  local restore_client = vim.lsp.get_clients({ name = 'netbeans' })[1]
  local restore_session = restore_client and state.for_client(restore_client.id)
  local restore_cache = restore_session and restore_session.cache_dir
  write_file(vim.fs.joinpath(restore_cache, 'restore-sentinel.dat'), { 'blocked' })
  vim.fn.setfperm(restore_cache, 'r-xr-xr-x')
  local before_restore_id = restore_client.id
  notifications = {}
  vim.cmd('NbReload ' .. vim.fn.fnameescape(project))
  local restored = vim.wait(8000, function()
    local clients = vim.lsp.get_clients({ name = 'netbeans' })
    return #clients == 1
      and clients[1].id ~= before_restore_id
      and log_line_count(log_path, 'start') >= 4
      and vim.lsp.buf_is_attached(buf, clients[1].id)
  end, 20)
  check('failed reload restores stopped local client', restored, true)
  check('failed reload reports restoring client', last_notification_contains('restoring NetBeans LSP project'), true)
  check('restored client publishes ready cache', wait_cache_ready(project), true)
  vim.fn.setfperm(restore_cache, 'rwxr-xr-x')
  stop_all_clients()
  for _, b in ipairs(bufs) do
    vim.api.nvim_buf_delete(b, { force = true })
  end
end

local function run()
  test_index_lifecycle()
  test_clean_exit_requirement()
  test_fingerprint_symlinks()
  test_index_clear_all_and_cross_process_lock()
  test_cache_filesystem_errors_and_retry()
  test_failed_launch_releases_cache_lock()
  test_plugin_persistent_cache_and_commands()
  test_clear_ownership_refuses_live_writers()
  test_orphan_writer_generation_isolation()
  test_interrupted_indexing_lifecycle()
  test_abrupt_writer_exit_after_indexing()
  test_user_handler_override_observes_completion()
  test_early_completion_before_initialize()
  test_pidfile_records_and_async_watch()
  test_pid_delayed_publication_fallback()
  test_pid_failed_publication_refuses_start()
  test_pid_unpublished_live_writer_not_clearable_reusable()
  test_nondetached_launcher_child_falls_back_isolated()
  test_plugin_cache_failure_falls_back_isolated()
  test_reload_commands_safe_behavior()
end

run()

vim.env.HOME = saved_env.HOME
vim.env.JAVA_HOME = saved_env.JAVA_HOME
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME

if failures == 0 then
  io.stdout:write(('INDEX PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d index checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
