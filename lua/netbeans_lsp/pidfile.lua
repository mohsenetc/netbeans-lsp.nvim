--- Per-session server PID publication helpers for the stdio spawn wrapper.
---
--- Neovim 0.13 exposes the RPC transport process handle, but Neovim 0.12's
--- public RPC client does not. The POSIX shell wrapper atomically publishes its
--- own pid before exec (so the pid remains the real server process id), and the
--- plugin watches the record asynchronously without blocking the editor.

local M = {}

--- Parse one complete PID record. Missing, partial, malformed, or extra
--- records are rejected rather than extracting a numeric prefix.
--- @param text string|nil
--- @return integer|nil
function M.parse(text)
  if type(text) ~= 'string' then
    return nil
  end
  local digits = text:match('^%s*(%d+)%s*$')
  if not digits then
    return nil
  end
  local pid = tonumber(digits)
  if not pid or pid <= 0 or pid > 2147483647 then
    return nil
  end
  return pid
end

--- Single non-blocking read of the PID file.
--- @param path string|nil
--- @return integer|nil
function M.read(path)
  if type(path) ~= 'string' or path == '' then
    return nil
  end
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return M.parse(text)
end

--- Build the POSIX shell wrapper that atomically publishes $$ before exec.
--- Publication failure exits before exec so a server can never run live
--- without its pid record having been published.
--- @param stderr_log string
--- @param pid_file string
--- @param cmd string[]
--- @return string[]
function M.wrap_command(stderr_log, pid_file, cmd)
  local spawn_cmd = {
    '/bin/sh',
    '-c',
    'log=$1; pidfile=$2; shift 2; '
      .. 'tmp="${pidfile}.tmp"; '
      .. 'if ! printf "%s\\n" "$$" > "$tmp" 2>>"$log" || ! mv -f "$tmp" "$pidfile" 2>>"$log"; then '
      .. 'rm -f "$tmp" 2>/dev/null || :; '
      .. 'printf "%s\\n" "NetBeans LSP: could not publish server pid; refusing to start" >> "$log" 2>/dev/null || :; '
      .. 'exit 1; '
      .. 'fi; '
      .. 'exec "$@" 2>>"$log"',
    'netbeans-lsp.nvim',
    stderr_log,
    pid_file,
  }
  vim.list_extend(spawn_cmd, cmd)
  return spawn_cmd
end

--- Watch for a delayed PID record without blocking the editor. Performs one
--- immediate read, then polls on a libuv timer until a complete valid record is
--- available or the timeout elapses.
--- @param path string
--- @param opts table { interval_ms?: integer, timeout_ms?: integer, on_pid: fun(pid: integer), on_timeout?: fun() }
--- @return fun() stop
function M.watch(path, opts)
  opts = opts or {}
  local on_pid = opts.on_pid
  local on_timeout = opts.on_timeout
  local interval = tonumber(opts.interval_ms) or 10
  local timeout = tonumber(opts.timeout_ms) or 5000
  local uv = vim.uv or vim.loop
  local stopped = false
  local timer
  local deadline = uv.now() + timeout

  local function stop()
    if stopped then
      return
    end
    stopped = true
    if timer then
      pcall(timer.stop, timer)
      pcall(timer.close, timer)
      timer = nil
    end
  end

  local function invoke_pid(pid)
    stop()
    if type(on_pid) == 'function' then
      on_pid(pid)
    end
  end

  local function invoke_timeout()
    stop()
    if type(on_timeout) == 'function' then
      on_timeout()
    end
  end

  local schedule
  local function check()
    if stopped then
      return
    end
    local pid = M.read(path)
    if pid then
      invoke_pid(pid)
      return
    end
    if timeout <= 0 or uv.now() >= deadline then
      invoke_timeout()
      return
    end
    schedule()
  end

  schedule = function()
    if stopped then
      return
    end
    local current = uv.new_timer()
    if not current then
      vim.defer_fn(function()
        if timer == current then
          timer = nil
        end
        check()
      end, interval)
      return
    end
    timer = current
    current:start(
      interval,
      0,
      vim.schedule_wrap(function()
        if timer == current then
          pcall(current.stop, current)
          pcall(current.close, current)
          timer = nil
        end
        check()
      end)
    )
  end

  local initial = M.read(path)
  if initial then
    invoke_pid(initial)
    return stop
  end
  if timeout <= 0 then
    invoke_timeout()
    return stop
  end
  schedule()
  return stop
end

return M
