--- Download, checksum verification, and archive extraction helpers.
---
--- Downloads are resumed with curl (`-C -`) when a partial `.part` file
--- exists, verified before being moved into place, and never installed from
--- unverified bytes. Stalled transfers are bounded with curl's speed-time
--- limit, and both sync and async downloads can be cancelled while preserving
--- the partial file for resume.

local M = {}

local uv = vim.uv or vim.loop

local active = {
  cancelled = false,
  proc = nil,
  async_handle = nil,
}

local function defer(fn)
  vim.schedule(fn)
end

local function digest_length(algorithm)
  return algorithm == 'sha256' and 64 or 128
end

local function trim_checksum(text)
  if type(text) ~= 'string' then
    return nil
  end
  local hex = text:match('^%s*([%x]+)')
  return hex and hex:lower() or nil
end
M.trim_checksum = trim_checksum

--- Parse a digest from shasum/sha*sum or OpenSSL output.
--- OpenSSL prints `SHA512(file)= <digest>` (and SHA2-512(...)); only accept a
--- complete digest of the requested algorithm's length.
--- @param text string
--- @param algorithm string|nil
--- @return string|nil
function M.parse_checksum_output(text, algorithm)
  local len = digest_length(algorithm or 'sha512')
  for line in tostring(text or ''):gmatch('[^\r\n]+') do
    local hex = line:match('^%s*(%x+)%s') or line:match('=%s*(%x+)%s*$')
    if hex and #hex == len then
      return hex:lower()
    end
  end
  for token in tostring(text or ''):gmatch('%x+') do
    if #token == len then
      return token:lower()
    end
  end
  return nil
end

local function run_sync(cmd, opts)
  local ok, result = pcall(vim.system, cmd, opts or { text = true })
  if not ok or not result then
    return nil, tostring(result)
  end
  local res = result:wait()
  return res
end

--- @param algorithm string 'sha512' or 'sha256'
--- @return string|nil binary, string[] args_prefix
local function checksum_command(algorithm)
  local algo = algorithm == 'sha256' and '256' or '512'
  if vim.fn.executable('shasum') == 1 then
    return 'shasum', { '-a', algo }
  end
  local sum_tool = algorithm == 'sha256' and 'sha256sum' or 'sha512sum'
  if vim.fn.executable(sum_tool) == 1 then
    return sum_tool, {}
  end
  if vim.fn.executable('openssl') == 1 then
    return 'openssl', { 'dgst', '-sha' .. algo }
  end
  return nil, {}
end

--- Compute a file checksum. Returns lowercase hex digest.
--- @param path string
--- @param algorithm string|nil 'sha512' (default) or 'sha256'
--- @return string|nil digest
--- @return string|nil err
function M.compute_checksum(path, algorithm)
  algorithm = algorithm or 'sha512'
  if vim.fn.filereadable(path) ~= 1 then
    return nil, 'file not readable: ' .. tostring(path)
  end
  local tool, prefix = checksum_command(algorithm)
  if not tool then
    return nil, 'no checksum tool found (looked for shasum, ' .. algorithm .. 'sum, openssl)'
  end
  local cmd = { tool }
  vim.list_extend(cmd, prefix)
  vim.list_extend(cmd, { path })
  local res, start_err = run_sync(cmd)
  if not res then
    return nil, start_err or ('failed to start ' .. tool)
  end
  if res.code ~= 0 then
    local detail = vim.trim((res.stderr or '') .. (res.stdout or ''))
    return nil, ('%s failed: %s'):format(tool, detail)
  end
  local hex = M.parse_checksum_output(res.stdout, algorithm)
  if not hex then
    return nil, 'could not parse ' .. algorithm .. ' checksum output from ' .. tool
  end
  return hex:lower()
end

--- Verify a file against an expected checksum. Returns true, or false + error
--- when the checksum differs, or nil + error when it cannot be computed.
--- @param path string
--- @param algorithm string|nil
--- @param expected string
--- @return boolean|nil ok
--- @return string|nil err
function M.verify_checksum(path, algorithm, expected)
  algorithm = algorithm or 'sha512'
  local want = trim_checksum(expected)
  if not want then
    return nil, 'missing expected checksum'
  end
  local len = digest_length(algorithm)
  if #want ~= len then
    return nil, ('expected %s checksum must be %d hex characters, got %d'):format(algorithm, len, #want)
  end
  local got, err = M.compute_checksum(path, algorithm)
  if not got then
    return nil, err
  end
  if got ~= want then
    return false, ('checksum mismatch for %s: expected %s, got %s'):format(path, want, got)
  end
  return true
end

--- Cancel the active curl transfer (sync or async), preserving its `.part`.
function M.cancel()
  active.cancelled = true
  if active.proc then
    local proc = active.proc
    active.proc = nil
    pcall(function()
      proc:kill(15)
    end)
  end
  if active.async_handle then
    local handle = active.async_handle
    active.async_handle = nil
    if type(handle) == 'table' and type(handle.kill) == 'function' then
      pcall(handle.kill, handle)
    elseif type(handle) == 'function' then
      pcall(handle)
    end
  end
end

--- @return boolean
function M.is_cancelled()
  return active.cancelled
end

local function reset_cancel()
  active.cancelled = false
  active.proc = nil
  active.async_handle = nil
end

--- Fetch a small text document (for example an Apache `.sha512` sidecar).
--- @param url string
--- @param opts table|nil
--- @return string|nil text
--- @return string|nil err
function M.http_text(url, opts)
  opts = opts or {}
  if vim.fn.executable('curl') ~= 1 then
    return nil, 'curl is required to download ' .. url
  end
  local cmd = {
    'curl',
    '-fsSL',
    '--connect-timeout',
    tostring(opts.connect_timeout or 20),
    '--max-time',
    tostring(opts.timeout or 60),
    url,
  }
  local res = run_sync(cmd)
  if not res or res.code ~= 0 then
    local detail = res and vim.trim(res.stderr or '') or 'failed to run curl'
    return nil, ('could not fetch %s: %s'):format(url, detail ~= '' and detail or 'curl failed')
  end
  return res.stdout or ''
end

--- Best-effort remote Content-Length for progress display.
--- @param url string
--- @param opts table|nil
--- @return integer|nil bytes
function M.remote_size(url, opts)
  opts = opts or {}
  if vim.fn.executable('curl') ~= 1 then
    return nil
  end
  local cmd = {
    'curl',
    '-fsSIL',
    '--connect-timeout',
    tostring(opts.connect_timeout or 15),
    '--max-time',
    tostring(opts.timeout or 30),
    url,
  }
  local res = run_sync(cmd)
  if not res or res.code ~= 0 then
    return nil
  end
  local size
  for value in (res.stdout or ''):gmatch('[Cc]ontent%-[Ll]ength:%s*(%d+)') do
    size = tonumber(value)
  end
  return size
end

--- @param path string
--- @return integer
local function file_size(path)
  local st = uv.fs_stat(path)
  return st and st.size or 0
end

--- @param pid integer|nil
--- @return boolean
local function pid_alive(pid)
  if type(pid) ~= 'number' or pid <= 0 then
    return false
  end
  if pid == uv.os_getpid() then
    return true
  end
  local ok, err = uv.kill(pid, 0)
  if ok == 0 or ok == true then
    return true
  end
  if type(err) == 'string' and err:upper():find('PERM', 1, true) then
    return true
  end
  return false
end

local function new_partial_path(dest)
  return dest
    .. ('.part-%d-%d-%d'):format(
      uv.os_getpid(),
      math.floor(uv.hrtime()),
      math.random(100000, 999999)
    )
end

--- @param path string
--- @return integer|nil
local function read_pidfile(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*l')
  fd:close()
  return tonumber(vim.trim(text or ''))
end

--- Find the newest partial file for `dest` whose writer is known to be gone.
--- Every transfer gets its own new-style partial pathname (`<dest>.part-*`)
--- and records the curl child PID in `<part>.pid`. A new-style partial is
--- adopted only when its ownership file exists and names a process that is no
--- longer alive; missing/unreadable ownership is treated as unknown and never
--- adopted. Legacy exact `<dest>.part` files may be adopted unless a live
--- ownership PID is recorded.
--- @param dest string
--- @return table|nil { path, pidfile, mtime }
local function find_quiescent_partial(dest)
  local dir = vim.fs.dirname(dest)
  local base = vim.fs.basename(dest)
  local prefix = base .. '.part'
  local handle = uv.fs_scandir(dir)
  if not handle then
    return nil
  end
  local best
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(-4) ~= '.pid' then
      local legacy = name == prefix
      local new_style = name:sub(1, #prefix + 1) == prefix .. '-'
      if legacy or new_style then
        local path = vim.fs.joinpath(dir, name)
        local pidfile = path .. '.pid'
        local pid = read_pidfile(pidfile)
        local quiescent
        if pid and pid_alive(pid) then
          quiescent = false
        elseif new_style then
          -- Conservative: new-style partials need confirmed dead ownership.
          quiescent = pid ~= nil and not pid_alive(pid)
        else
          quiescent = not pid
        end
        if quiescent then
          local st = uv.fs_stat(path)
          local mtime = st
              and st.mtime
              and (st.mtime.sec * 1000 + math.floor((st.mtime.nsec or 0) / 1000000))
            or 0
          if not best or mtime > best.mtime then
            best = { path = path, pidfile = pidfile, mtime = mtime }
          end
        end
      end
    end
  end
  return best
end

--- Give each attempt its own partial path and adopt one quiescent partial from
--- an interrupted previous writer when available.
--- @param dest string
--- @return string part_path
--- @return boolean adopted
local function prepare_partial(dest)
  local part = new_partial_path(dest)
  local candidate = find_quiescent_partial(dest)
  if candidate then
    local moved = uv.fs_rename(candidate.path, part)
    if moved then
      pcall(os.remove, candidate.pidfile)
      return part, true
    end
  end
  return part, false
end

local function remove_partial(part)
  pcall(os.remove, part)
  pcall(os.remove, part .. '.pid')
end

local function clear_partial_owner(part)
  pcall(os.remove, part .. '.pid')
end

-- The pidfile is durable ownership proof: it is kept (not removed) after the
-- child exits so a later process can distinguish a confirmed-dead writer from
-- unknown ownership. The download layer removes it once the partial is
-- adopted, discarded, or moved into place. The TERM/INT trap waits for the
-- curl child to actually exit before the wrapper exits, so ownership cannot
-- disappear while the child is still writing.
local CURL_WATCH_SCRIPT = [[
parent="$1"; pidfile="$2"; shift 2
"$@" &
child=$!
printf "%s\n" "$child" > "$pidfile"
watcher=""
cleanup() {
  if [ -n "$child" ]; then
    kill "$child" 2>/dev/null
    wait "$child" 2>/dev/null
  fi
  if [ -n "$watcher" ]; then
    kill "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null
  fi
}
trap 'cleanup; exit 143' TERM INT
( while kill -0 "$parent" 2>/dev/null; do sleep 0.05; done; kill "$child" 2>/dev/null; sleep 2; kill -9 "$child" 2>/dev/null ) &
watcher=$!
wait "$child"
status=$?
kill "$watcher" 2>/dev/null
wait "$watcher" 2>/dev/null
exit "$status"
]]

--- Wrap a curl invocation so the transfer process dies with this Neovim
--- process and its PID is recorded for quiescent-partial adoption.
--- @param cmd string[]
--- @param part_path string
--- @return string[] wrapped
--- @return string pidfile
local function wrap_curl_command(cmd, part_path)
  local pidfile = part_path .. '.pid'
  if vim.fn.has('win32') == 1 then
    return cmd, pidfile
  end
  local wrapped = {
    '/bin/sh',
    '-c',
    CURL_WATCH_SCRIPT,
    'netbeans-lsp.nvim-curl',
    tostring(uv.os_getpid()),
    pidfile,
  }
  vim.list_extend(wrapped, cmd)
  return wrapped, pidfile
end

--- Build curl arguments shared by sync and async transfers.
--- @param url string
--- @param part_path string
--- @param opts table
--- @param resume boolean
--- @return string[]
local function curl_args(url, part_path, opts, resume)
  local cmd = {
    'curl',
    '-fL',
    '--no-progress-meter',
    '--retry',
    tostring(opts.retries == nil and 3 or opts.retries),
    '--retry-delay',
    '1',
    '--connect-timeout',
    tostring(opts.connect_timeout or 30),
    '--speed-limit',
    tostring(opts.speed_limit or 1024),
    '--speed-time',
    tostring(opts.speed_time or opts.stall_timeout or 60),
    '-o',
    part_path,
  }
  if resume then
    vim.list_extend(cmd, { '-C', '-' })
  end
  cmd[#cmd + 1] = url
  return cmd
end

--- Default transport using curl, resuming a `.part` file when possible.
--- @param url string
--- @param part_path string
--- @param opts table
--- @return boolean|nil ok
--- @return string|nil err
function M.curl_transport(url, part_path, opts)
  opts = opts or {}
  if vim.fn.executable('curl') ~= 1 then
    return nil, 'curl is required to download ' .. url
  end
  local function run(resume)
    local cmd = curl_args(url, part_path, opts, resume)
    local wrapped = wrap_curl_command(cmd, part_path)
    local done = false
    local result
    local ok_spawn, proc = pcall(vim.system, wrapped, { text = true }, function(res)
      result = res
      done = true
    end)
    if not ok_spawn or not proc then
      return nil, 'could not start curl: ' .. tostring(proc)
    end
    active.proc = proc
    local interval = opts.progress_interval or 150
    local next_update = 0
    while not done do
      local ok_wait, code = vim.wait(50, function()
        return done
      end, 25)
      if active.cancelled then
        pcall(function()
          proc:kill(15)
        end)
        vim.wait(1000, function()
          return done
        end, 20)
        active.proc = nil
        return nil, 'download cancelled'
      end
      if not ok_wait and code == -2 then
        active.cancelled = true
        pcall(function()
          proc:kill(15)
        end)
        vim.wait(1000, function()
          return done
        end, 20)
        active.proc = nil
        return nil, 'download interrupted'
      end
      local now = uv.now()
      if opts.on_progress and now >= next_update then
        next_update = now + interval
        opts.on_progress(file_size(part_path))
      end
    end
    active.proc = nil
    if active.cancelled then
      return nil, 'download cancelled'
    end
    if opts.on_progress then
      opts.on_progress(file_size(part_path))
    end
    if result.code == 0 then
      return true
    end
    local detail = vim.trim(result.stderr or '')
    return nil, ('curl failed with exit code %d%s'):format(
      result.code,
      detail ~= '' and (': ' .. detail) or ''
    )
  end

  local had_partial = file_size(part_path) > 0
  local ok, err = run(had_partial)
  if not ok and had_partial and not active.cancelled then
    -- A server may not support Range requests or the partial file may be
    -- stale. Restart once from scratch.
    remove_partial(part_path)
    ok, err = run(false)
  end
  return ok, err
end

--- Download a file, verify its checksum, and atomically move it to `dest`.
--- @param url string
--- @param dest string
--- @param opts table {
---   algorithm = 'sha512'|'sha256',
---   checksum = string|nil,
---   checksum_url = string|nil,
---   on_progress = fun(info: {received: integer, total: integer|nil, percent: number|nil})|nil,
---   transport = function(url, part_path, ctx): boolean|nil, string|nil,
---   async_transport = function(url, part_path, ctx, cb): table|nil,
---   http_text = function(url, opts): string|nil, string|nil,
---   total_size = integer|nil,
---   no_head = boolean|nil,
--- }
--- @return table|nil result
--- @return string|nil err
function M.download(url, dest, opts)
  opts = opts or {}
  reset_cancel()
  if type(url) ~= 'string' or url == '' then
    return nil, 'download URL is empty'
  end
  if type(dest) ~= 'string' or dest == '' then
    return nil, 'download destination is empty'
  end
  local algorithm = opts.algorithm or 'sha512'
  local checksum = opts.checksum
  if not checksum and opts.checksum_url then
    local fetch = opts.http_text or M.http_text
    local text, err = fetch(opts.checksum_url, opts)
    if not text then
      return nil, err or ('could not fetch checksum from ' .. opts.checksum_url)
    end
    checksum = text
  end
  local parsed = M.parse_checksum_output(checksum, algorithm)
  if not parsed then
    return nil, 'a verified checksum is required to download ' .. url
  end

  if vim.fn.filereadable(dest) == 1 then
    local ok = M.verify_checksum(dest, algorithm, parsed)
    if ok == true then
      return { path = dest, checksum = parsed, cached = true }
    end
    os.remove(dest)
  end

  vim.fn.mkdir(vim.fs.dirname(dest), 'p')
  local part = prepare_partial(dest)
  local total = opts.total_size
  if total == nil and opts.on_progress and not opts.no_head then
    local remote_size_fn = opts.remote_size or M.remote_size
    total = remote_size_fn(url, opts)
  end

  local function report(received)
    if not opts.on_progress then
      return
    end
    received = tonumber(received) or 0
    local percent
    if total and total > 0 then
      percent = received * 100 / total
    end
    opts.on_progress({ received = received, total = total, percent = percent, path = part })
  end

  local transport = opts.transport or M.curl_transport
  local transport_opts = vim.tbl_extend('force', vim.deepcopy(opts), {
    algorithm = algorithm,
    checksum = parsed,
    total = total,
    on_progress = report,
  })
  local ok, err = transport(url, part, transport_opts)
  if not ok then
    return nil, err or 'failed to download ' .. url
  end

  local verified, verify_err = M.verify_checksum(part, algorithm, parsed)
  if verified ~= true then
    remove_partial(part)
    return nil, verify_err or 'download checksum verification failed'
  end
  local renamed, rename_err = uv.fs_rename(part, dest)
  if not renamed then
    return nil, 'could not move downloaded file into place: ' .. tostring(rename_err)
  end
  clear_partial_owner(part)
  return { path = dest, checksum = parsed, cached = false }
end

-- Async download stack --------------------------------------------------------

local function run_command_async(cmd, opts, cb)
  opts = opts or {}
  local tracked = opts.track ~= false
  local proc
  local function clear_tracked()
    if tracked and active.proc == proc then
      active.proc = nil
    end
  end
  local function scheduled(...)
    local args = { ... }
    local n = select('#', ...)
    clear_tracked()
    defer(function()
      cb((table.unpack or unpack)(args, 1, n))
    end)
  end
  local ok, spawned = pcall(vim.system, cmd, { text = opts.text ~= false }, function(res)
    scheduled(res)
  end)
  if not ok or not spawned then
    scheduled(nil, tostring(spawned))
    return nil
  end
  proc = spawned
  if tracked and active.proc == nil then
    active.proc = proc
  end
  return proc
end

--- @param url string
--- @param opts table|nil
--- @param cb fun(text: string|nil, err: string|nil)
function M.http_text_async(url, opts, cb)
  opts = opts or {}
  if vim.fn.executable('curl') ~= 1 then
    defer(function()
      cb(nil, 'curl is required to download ' .. url)
    end)
    return
  end
  local cmd = {
    'curl',
    '-fsSL',
    '--connect-timeout',
    tostring(opts.connect_timeout or 20),
    '--max-time',
    tostring(opts.timeout or 60),
    url,
  }
  run_command_async(cmd, { text = true }, function(res)
    if not res then
      cb(nil, 'failed to run curl')
      return
    end
    if res.code ~= 0 then
      local detail = vim.trim(res.stderr or '')
      cb(nil, ('could not fetch %s: %s'):format(url, detail ~= '' and detail or 'curl failed'))
      return
    end
    cb(res.stdout or '')
  end)
end

--- @param url string
--- @param opts table|nil
--- @param cb fun(size: integer|nil)
function M.remote_size_async(url, opts, cb)
  opts = opts or {}
  if vim.fn.executable('curl') ~= 1 then
    defer(function()
      cb(nil)
    end)
    return
  end
  local cmd = {
    'curl',
    '-fsSIL',
    '--connect-timeout',
    tostring(opts.connect_timeout or 15),
    '--max-time',
    tostring(opts.timeout or 30),
    url,
  }
  run_command_async(cmd, { text = true }, function(res)
    if not res or res.code ~= 0 then
      cb(nil)
      return
    end
    local size
    for value in (res.stdout or ''):gmatch('[Cc]ontent%-[Ll]ength:%s*(%d+)') do
      size = tonumber(value)
    end
    cb(size)
  end)
end

--- @param path string
--- @param algorithm string|nil
--- @param cb fun(digest: string|nil, err: string|nil)
function M.compute_checksum_async(path, algorithm, cb)
  algorithm = algorithm or 'sha512'
  if vim.fn.filereadable(path) ~= 1 then
    defer(function()
      cb(nil, 'file not readable: ' .. tostring(path))
    end)
    return
  end
  local tool, prefix = checksum_command(algorithm)
  if not tool then
    defer(function()
      cb(nil, 'no checksum tool found (looked for shasum, ' .. algorithm .. 'sum, openssl)')
    end)
    return
  end
  local cmd = { tool }
  vim.list_extend(cmd, prefix)
  vim.list_extend(cmd, { path })
  run_command_async(cmd, { text = true }, function(res)
    if not res then
      cb(nil, 'failed to start ' .. tool)
      return
    end
    if res.code ~= 0 then
      local detail = vim.trim((res.stderr or '') .. (res.stdout or ''))
      cb(nil, ('%s failed: %s'):format(tool, detail))
      return
    end
    local hex = M.parse_checksum_output(res.stdout, algorithm)
    if not hex then
      cb(nil, 'could not parse ' .. algorithm .. ' checksum output from ' .. tool)
      return
    end
    cb(hex:lower())
  end)
end

--- @param path string
--- @param algorithm string|nil
--- @param expected string
--- @param cb fun(ok: boolean|nil, err: string|nil)
function M.verify_checksum_async(path, algorithm, expected, cb)
  algorithm = algorithm or 'sha512'
  local want = trim_checksum(expected)
  local len = digest_length(algorithm)
  if not want or #want ~= len then
    local err = not want and 'missing expected checksum'
      or ('expected %s checksum must be %d hex characters, got %d'):format(algorithm, len, #want)
    defer(function()
      cb(nil, err)
    end)
    return
  end
  M.compute_checksum_async(path, algorithm, function(got, err)
    if not got then
      cb(nil, err)
      return
    end
    if got ~= want then
      cb(false, ('checksum mismatch for %s: expected %s, got %s'):format(path, want, got))
      return
    end
    cb(true)
  end)
end

--- Async curl transport. Returns a handle that can be killed on cancellation.
--- @param url string
--- @param part_path string
--- @param opts table
--- @param cb fun(ok: boolean|nil, err: string|nil)
--- @return table|nil handle
function M.curl_transport_async(url, part_path, opts, cb)
  opts = opts or {}
  if vim.fn.executable('curl') ~= 1 then
    defer(function()
      cb(nil, 'curl is required to download ' .. url)
    end)
    return nil
  end
  local handle = { killed = false, kill = function() end }

  local function run(resume, done)
    local cmd = curl_args(url, part_path, opts, resume)
    local wrapped = wrap_curl_command(cmd, part_path)
    local finished = false
    local timer = uv.new_timer()
    local function cleanup()
      if timer then
        pcall(timer.stop, timer)
        pcall(timer.close, timer)
        timer = nil
      end
    end
    local function finish(ok, err)
      if finished then
        return
      end
      finished = true
      cleanup()
      if active.proc then
        active.proc = nil
      end
      done(ok, err)
    end
    local proc
    local ok_spawn, spawned = pcall(vim.system, wrapped, { text = true }, function(res)
      defer(function()
        if active.cancelled or handle.killed then
          finish(nil, 'download cancelled')
        elseif res.code == 0 then
          finish(true)
        else
          local detail = vim.trim(res.stderr or '')
          finish(
            nil,
            ('curl failed with exit code %d%s'):format(res.code, detail ~= '' and (': ' .. detail) or '')
          )
        end
      end)
    end)
    if not ok_spawn or not spawned then
      cleanup()
      defer(function()
        done(nil, 'could not start curl: ' .. tostring(spawned))
      end)
      return
    end
    proc = spawned
    active.proc = proc
    handle.kill = function()
      handle.killed = true
      if proc and not finished then
        pcall(function()
          proc:kill(15)
        end)
      end
    end
    if opts.on_progress and timer then
      timer:start(0, opts.progress_interval or 150, function()
        if finished or active.cancelled or handle.killed then
          return
        end
        defer(function()
          if not finished and not active.cancelled and not handle.killed then
            opts.on_progress(file_size(part_path))
          end
        end)
      end)
    end
  end

  local had_partial = file_size(part_path) > 0
  run(had_partial, function(ok, err)
    if ok and opts.on_progress then
      opts.on_progress(file_size(part_path))
    end
    if not ok and had_partial and not active.cancelled and not handle.killed then
      remove_partial(part_path)
      run(false, cb)
    else
      defer(function()
        cb(ok, err)
      end)
    end
  end)
  return handle
end

--- Async download with verification. Invokes `cb(result, err)` on the main
--- loop. `opts.async_transport(url, part_path, ctx, cb)` may be supplied for
--- testing; it should call `cb(ok, err)` and may return `{ kill = fn }`.
--- @param url string
--- @param dest string
--- @param opts table
--- @param cb fun(result: table|nil, err: string|nil)
function M.download_async(url, dest, opts, cb)
  opts = opts or {}
  reset_cancel()
  local function fail(err)
    defer(function()
      cb(nil, err)
    end)
  end
  if type(url) ~= 'string' or url == '' then
    fail('download URL is empty')
    return
  end
  if type(dest) ~= 'string' or dest == '' then
    fail('download destination is empty')
    return
  end
  local algorithm = opts.algorithm or 'sha512'

  local function begin(checksum_text)
    if active.cancelled then
      fail('download cancelled')
      return
    end
    local parsed = M.parse_checksum_output(checksum_text, algorithm)
    if not parsed then
      fail('a verified checksum is required to download ' .. url)
      return
    end
    local function download_now()
      if active.cancelled then
        fail('download cancelled')
        return
      end
      vim.fn.mkdir(vim.fs.dirname(dest), 'p')
      local part = prepare_partial(dest)
      local total = opts.total_size
      local function after_total()
        if active.cancelled then
          fail('download cancelled')
          return
        end
        local function report(received)
          if not opts.on_progress then
            return
          end
          received = tonumber(received) or 0
          local percent
          if total and total > 0 then
            percent = received * 100 / total
          end
          opts.on_progress({ received = received, total = total, percent = percent, path = part })
        end
        local transport = opts.async_transport or M.curl_transport_async
        local transport_opts = vim.tbl_extend('force', vim.deepcopy(opts), {
          algorithm = algorithm,
          checksum = parsed,
          total = total,
          on_progress = report,
        })
        local handle = transport(url, part, transport_opts, function(ok, err)
          defer(function()
            if active.cancelled then
              cb(nil, 'download cancelled')
              return
            end
            if not ok then
              cb(nil, err or ('failed to download ' .. url))
              return
            end
            M.verify_checksum_async(part, algorithm, parsed, function(verified, verr)
              if active.cancelled then
                cb(nil, 'download cancelled')
                return
              end
              if verified ~= true then
                remove_partial(part)
                cb(nil, verr or 'download checksum verification failed')
                return
              end
              local renamed, rename_err = uv.fs_rename(part, dest)
              if not renamed then
                cb(nil, 'could not move downloaded file into place: ' .. tostring(rename_err))
                return
              end
              clear_partial_owner(part)
              cb({ path = dest, checksum = parsed, cached = false })
            end)
          end)
        end)
        active.async_handle = handle
      end

      if total == nil and opts.on_progress and not opts.no_head then
        local remote_size_async = opts.remote_size_async or M.remote_size_async
        remote_size_async(url, opts, function(size)
          if active.cancelled then
            fail('download cancelled')
            return
          end
          total = size
          after_total()
        end)
      else
        after_total()
      end
    end

    if vim.fn.filereadable(dest) == 1 then
      if active.cancelled then
        fail('download cancelled')
        return
      end
      M.verify_checksum_async(dest, algorithm, parsed, function(ok)
        if active.cancelled then
          fail('download cancelled')
          return
        end
        if ok == true then
          cb({ path = dest, checksum = parsed, cached = true })
          return
        end
        os.remove(dest)
        download_now()
      end)
    else
      download_now()
    end
  end

  if active.cancelled then
    fail('download cancelled')
  elseif opts.checksum then
    begin(opts.checksum)
  elseif opts.checksum_url then
    local fetch = opts.async_http_text or M.http_text_async
    fetch(opts.checksum_url, opts, function(text, err)
      if active.cancelled then
        fail('download cancelled')
        return
      end
      if not text then
        fail(err or ('could not fetch checksum from ' .. opts.checksum_url))
        return
      end
      begin(text)
    end)
  else
    fail('a verified checksum is required to download ' .. url)
  end
end

--- Extract a zip archive (such as the NetBeans VSIX) into `dest_dir`.
--- @param archive string
--- @param dest_dir string
--- @param opts { pattern = string|string[]|nil }|nil
--- @return boolean|nil ok
--- @return string|nil err
function M.extract_zip(archive, dest_dir, opts)
  opts = opts or {}
  if vim.fn.executable('unzip') ~= 1 then
    return nil, 'unzip is required to extract ' .. archive
  end
  if vim.fn.filereadable(archive) ~= 1 then
    return nil, 'archive not found: ' .. archive
  end
  vim.fn.mkdir(dest_dir, 'p')
  local cmd = { 'unzip', '-q', '-o', archive }
  if opts.pattern then
    if type(opts.pattern) == 'table' then
      vim.list_extend(cmd, opts.pattern)
    else
      cmd[#cmd + 1] = opts.pattern
    end
  end
  vim.list_extend(cmd, { '-d', dest_dir })
  local res = run_sync(cmd)
  if not res or res.code ~= 0 then
    local detail = res and vim.trim((res.stderr or '') .. (res.stdout or '')) or 'failed to run unzip'
    return nil, 'unzip failed: ' .. detail
  end
  return true
end

--- @param archive string
--- @param dest_dir string
--- @param opts { pattern = string|string[]|nil }|nil
--- @param cb fun(ok: boolean|nil, err: string|nil)
function M.extract_zip_async(archive, dest_dir, opts, cb)
  opts = opts or {}
  if vim.fn.executable('unzip') ~= 1 then
    defer(function()
      cb(nil, 'unzip is required to extract ' .. archive)
    end)
    return
  end
  if vim.fn.filereadable(archive) ~= 1 then
    defer(function()
      cb(nil, 'archive not found: ' .. archive)
    end)
    return
  end
  vim.fn.mkdir(dest_dir, 'p')
  local cmd = { 'unzip', '-q', '-o', archive }
  if opts.pattern then
    if type(opts.pattern) == 'table' then
      vim.list_extend(cmd, opts.pattern)
    else
      cmd[#cmd + 1] = opts.pattern
    end
  end
  vim.list_extend(cmd, { '-d', dest_dir })
  run_command_async(cmd, { text = true }, function(res)
    if not res then
      cb(nil, 'failed to run unzip')
      return
    end
    if res.code ~= 0 then
      local detail = vim.trim((res.stderr or '') .. (res.stdout or ''))
      cb(nil, 'unzip failed: ' .. detail)
      return
    end
    cb(true)
  end)
end

--- @param archive string
--- @param dest_dir string
--- @param cb fun(ok: boolean|nil, err: string|nil)
function M.extract_tar_gz_async(archive, dest_dir, cb)
  if vim.fn.executable('tar') ~= 1 then
    defer(function()
      cb(nil, 'tar is required to extract ' .. archive)
    end)
    return
  end
  if vim.fn.filereadable(archive) ~= 1 then
    defer(function()
      cb(nil, 'archive not found: ' .. archive)
    end)
    return
  end
  vim.fn.mkdir(dest_dir, 'p')
  run_command_async({ 'tar', '-xzf', archive, '-C', dest_dir }, { text = true }, function(res)
    if not res then
      cb(nil, 'failed to run tar')
      return
    end
    if res.code ~= 0 then
      local detail = vim.trim((res.stderr or '') .. (res.stdout or ''))
      cb(nil, 'tar failed: ' .. detail)
      return
    end
    cb(true)
  end)
end

--- Extract a .tar.gz archive (used for managed JDKs) into `dest_dir`.
--- @param archive string
--- @param dest_dir string
--- @return boolean|nil ok
--- @return string|nil err
function M.extract_tar_gz(archive, dest_dir)
  if vim.fn.executable('tar') ~= 1 then
    return nil, 'tar is required to extract ' .. archive
  end
  if vim.fn.filereadable(archive) ~= 1 then
    return nil, 'archive not found: ' .. archive
  end
  vim.fn.mkdir(dest_dir, 'p')
  local res = run_sync({ 'tar', '-xzf', archive, '-C', dest_dir })
  if not res or res.code ~= 0 then
    local detail = res and vim.trim((res.stderr or '') .. (res.stdout or '')) or 'failed to run tar'
    return nil, 'tar failed: ' .. detail
  end
  return true
end

return M
