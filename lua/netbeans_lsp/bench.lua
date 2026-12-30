--- Milestone 2.5 benchmark helpers: timing statistics and environment capture.
--- Pure helpers only; the live measurement drivers are tests/bench_scenario.lua
--- and tests/benchmark.sh. No measured values live here.

local platform = require('netbeans_lsp.platform')

local M = {}

--- Nearest-rank percentile helper (internal).
---@param sorted number[]
---@param p number 0..1
---@return number|nil
local function percentile(sorted, p)
  local n = #sorted
  if n == 0 then
    return nil
  end
  local rank = math.ceil(p * n)
  if rank < 1 then
    rank = 1
  end
  return sorted[rank]
end

--- Summary statistics for a list of millisecond samples.
--- Empty input yields count=0 and nil statistics (never fabricated zeros).
---@param samples number[]|nil
---@return {count: integer, min: number|nil, max: number|nil, median: number|nil, p95: number|nil, range: number|nil}
function M.stats(samples)
  local values = {}
  for _, v in ipairs(samples or {}) do
    local n = tonumber(v)
    if n ~= nil then
      values[#values + 1] = n
    end
  end
  table.sort(values)
  local count = #values
  if count == 0 then
    return { count = 0, min = nil, max = nil, median = nil, p95 = nil, range = nil }
  end
  local median
  if count % 2 == 1 then
    median = values[(count + 1) / 2]
  else
    median = (values[count / 2] + values[count / 2 + 1]) / 2
  end
  return {
    count = count,
    min = values[1],
    max = values[count],
    median = median,
    p95 = percentile(values, 0.95),
    range = values[count] - values[1],
  }
end

--- Group raw run records into per-server/per-metric statistics.
--- Each record: { server = string, metric = string, ms = number }
--- Records without a numeric ms are ignored (failures stay failures, not 0).
---@param records table[]
---@return table<string, table<string, table>> summary[server][metric] = stats
function M.summarize_runs(records)
  local grouped = {}
  for _, rec in ipairs(records or {}) do
    if type(rec) == 'table' and type(rec.server) == 'string' and type(rec.metric) == 'string' then
      local ms = tonumber(rec.ms)
      if ms ~= nil then
        grouped[rec.server] = grouped[rec.server] or {}
        grouped[rec.server][rec.metric] = grouped[rec.server][rec.metric] or {}
        table.insert(grouped[rec.server][rec.metric], ms)
      end
    end
  end
  local summary = {}
  for server, metrics in pairs(grouped) do
    summary[server] = {}
    for metric, samples in pairs(metrics) do
      summary[server][metric] = M.stats(samples)
    end
  end
  return summary
end

--- Deterministic server/metric ordering for summaries.
---@param summary table
---@return string[] servers sorted
function M.sorted_servers(summary)
  local servers = {}
  for server in pairs(summary or {}) do
    servers[#servers + 1] = server
  end
  table.sort(servers)
  return servers
end

---@param summary table
---@return string[] metrics sorted (union across servers)
function M.sorted_metrics(summary)
  local seen, metrics = {}, {}
  for _, by_metric in pairs(summary or {}) do
    for metric in pairs(by_metric) do
      if not seen[metric] then
        seen[metric] = true
        metrics[#metrics + 1] = metric
      end
    end
  end
  table.sort(metrics)
  return metrics
end

--- Display unit per metric. Latencies are milliseconds; count/size/hit
--- metrics are not durations and must not render under an ms header.
---@param metric string
---@return string
local function unit_for(metric)
  if metric == 'ide_files' then
    return 'count'
  elseif metric == 'cache_kib' then
    return 'KiB'
  elseif metric == 'cache_hit' then
    return 'hit'
  end
  return 'ms'
end

local function fmt_value(value, metric)
  if value == nil then
    return 'TBD'
  end
  return ('%.1f %s'):format(value, unit_for(metric))
end

--- Render a summary as a Markdown table. `unavailable` lists servers that
--- were requested but produced no records; they render as UNAVAILABLE rows
--- instead of being silently dropped or given invented numbers.
---@param summary table
---@param unavailable string[]|nil
---@return string
function M.format_table(summary, unavailable)
  summary = summary or {}
  local lines = {
    '| Server | Metric | n | median | p95 | min | max |',
    '|---|---|---:|---:|---:|---:|---:|',
  }
  local metrics = M.sorted_metrics(summary)
  for _, server in ipairs(M.sorted_servers(summary)) do
    for _, metric in ipairs(metrics) do
      local st = summary[server][metric]
      if st then
        lines[#lines + 1] = ('| %s | %s | %d | %s | %s | %s | %s |'):format(
          server,
          metric,
          st.count,
          fmt_value(st.median, metric),
          fmt_value(st.p95, metric),
          fmt_value(st.min, metric),
          fmt_value(st.max, metric)
        )
      end
    end
  end
  table.sort(unavailable or {})
  for _, server in ipairs(unavailable or {}) do
    lines[#lines + 1] = ('| %s | (all) | 0 | UNAVAILABLE | UNAVAILABLE | UNAVAILABLE | UNAVAILABLE |'):format(server)
  end
  return table.concat(lines, '\n') .. '\n'
end

--- Capture the pinned-environment record the roadmap requires.
--- `probes` may inject deterministic values in tests:
---   { nvim = string, uname = table, java_version = string|nil|function }
--- `java_version` may be a string, a function returning string|nil, or nil
--- (nil means: probe `java -version` when an executable is on PATH, else
--- report 'unknown'). Never raises.
---@param probes table|nil
---@return table env
function M.collect_env(probes)
  probes = probes or {}
  local uname
  if type(probes.uname) == 'table' then
    uname = probes.uname
  else
    local ok, result = pcall(vim.uv.os_uname)
    uname = ok and result or {}
  end
  local plat = platform.detect(uname)
  local nvim_version = probes.nvim
  if type(nvim_version) ~= 'string' or nvim_version == '' then
    local v = vim.version()
    nvim_version = ('%d.%d.%d'):format(v.major, v.minor, v.patch)
  end
  local java_version = probes.java_version
  if type(java_version) == 'function' then
    local ok, result = pcall(java_version)
    java_version = ok and result or nil
  end
  if java_version == nil and probes.java_version == nil then
    if vim.fn.executable('java') == 1 then
      local ok, out = pcall(vim.fn.systemlist, { 'java', '-version' })
      if ok and type(out) == 'table' then
        for _, line in ipairs(out) do
          if type(line) == 'string' and line ~= '' then
            java_version = line
            break
          end
        end
      end
    end
  end
  return {
    nvim = nvim_version,
    os = tostring(uname.sysname or plat.os),
    arch = plat.arch,
    platform_key = plat.key,
    java = (type(java_version) == 'string' and java_version ~= '' and java_version) or 'unknown',
  }
end

--- Render an environment record as `key=value` lines (stable order).
---@param env table
---@return string
function M.format_env(env)
  env = env or {}
  local keys = { 'nvim', 'os', 'arch', 'platform_key', 'java' }
  local lines = {}
  for _, key in ipairs(keys) do
    if env[key] ~= nil then
      lines[#lines + 1] = ('%s=%s'):format(key, tostring(env[key]))
    end
  end
  -- Caller-provided extra keys (hardware, server versions, ...) sorted.
  local extra = {}
  local known = {}
  for _, key in ipairs(keys) do
    known[key] = true
  end
  for key in pairs(env) do
    if not known[key] then
      extra[#extra + 1] = key
    end
  end
  table.sort(extra)
  for _, key in ipairs(extra) do
    lines[#lines + 1] = ('%s=%s'):format(key, tostring(env[key]))
  end
  return table.concat(lines, '\n')
end

--- High-resolution monotonic millisecond clock. `vim.uv.now()` returns
--- libuv's cached loop time, which does not advance while the loop is
--- blocked, so it can report 0 ms for a real blocking operation;
--- `vim.uv.hrtime()` is a nanosecond monotonic clock and does advance.
---@return number now_ms
function M.now_ms()
  return vim.uv.hrtime() / 1e6
end

--- Measure a callable with an injectable monotonic millisecond clock.
--- Errors propagate to the caller (a failed probe is a failed run).
---@param fn fun(): any
---@param clock fun(): number|nil defaults to M.now_ms (hrtime-based)
---@return number elapsed_ms, any result
function M.measure(fn, clock)
  clock = clock or M.now_ms
  local before = clock()
  local result = fn()
  local elapsed = clock() - before
  if elapsed < 0 then
    elapsed = 0
  end
  return elapsed, result
end

return M
