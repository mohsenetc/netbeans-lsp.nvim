--- Milestone 2.5 live benchmark scenario (one measured run).
--- Launched by tests/benchmark.sh inside an isolated headless Neovim.
---
--- Launch boundary: t0 is AFTER editor launch — it is set at this
--- script's first executable lines, excluding Neovim binary startup.
--- This is NOT the roadmap's wall-clock-from-launch boundary; the same
--- excluded preamble applies identically to every server, and no
--- process-launch-absolute claim is made from these numbers. The same
--- readiness-probe sequence applies to every server, so
--- startup/productive times are comparable across servers. `indexed_ms`
--- is a polling-detection timestamp: the first poll at/after the
--- transition (poll cadence 100-250 ms, plus any in-flight blocking
--- request), not the server's internal transition instant:
---   open Java file -> start server -> wait on_init (startup_ms)
---   -> poll definition+completion probes until BOTH answer correctly
---      (productive_ms; indexed_ms is observed independently during and
---       after polling and never gates the probes)
---   -> timed latency repeats (definition/completion samples)
---   -> diagnostics appear/clear latency
---   -> clean-shutdown check (a run whose client does not stop fails)
---
--- Environment:
---   NB_BENCH_SERVER        netbeans | jdtls | intellij
---   NB_BENCH_PROJECT       copied fixture project root
---   NB_BENCH_JAVA_REL      relative Java source (default src/main/java/demo/App.java)
---   NB_BENCH_LAUNCHER      NetBeans nbcode launcher (netbeans only)
---   NB_BENCH_JDK_HOME      server JDK home (netbeans only)
---   NB_BENCH_SERVER_CMD    plain command string for jdtls/intellij spawns.
---                          Generic vim.lsp.start launches only; this is NOT
---                          nvim-jdtls configuration parity (no workspace-
---                          specific bundles/settings are configured here).
---   NB_BENCH_EXPECTED_LABEL  completion label that must appear (default greet)
---   NB_BENCH_PROBE_PREFIX    inserted probe line prefix (default `    greeter.`)
---   NB_BENCH_DEFINITION_NEEDLE text search target in the Java file (default greeter.greet)
---   NB_BENCH_DEFINITION_SUFFIX expected definition URI suffix (default Greeter.java)
---   NB_BENCH_EDITING_REPEATS number of timed completion/definition samples (default 10)
---   NB_BENCH_TIMEOUT_MS    startup/readiness/index wait budget (default 120000)
---
--- Output lines (stdout): BENCH server=<s> metric=<m> ms=<n>, plus
--- BENCH server=<s> metric=cache_hit value=0|1 (NetBeans only).
--- A failed probe prints BENCH_FAIL and exits non-zero; it never emits a
--- fabricated 0 ms sample. `indexed_ms` is only emitted for NetBeans (it has
--- an observable indexing-complete signal); other servers omit it.

local repo_early = vim.env.NB_LSP_REPO
  or vim.uv.fs_realpath(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'):match('^(.*)/tests/[^/]+$') or '.')
if type(repo_early) == 'string' and repo_early ~= '' then
  vim.opt.rtp:prepend(repo_early)
end
local bench = require('netbeans_lsp.bench')
local t0 = bench.now_ms()
local now_ms = bench.now_ms

local server = vim.env.NB_BENCH_SERVER or 'netbeans'
local project_root = vim.uv.fs_realpath(vim.env.NB_BENCH_PROJECT) or vim.env.NB_BENCH_PROJECT
local java_rel = vim.env.NB_BENCH_JAVA_REL or 'src/main/java/demo/App.java'
local expected_label = vim.env.NB_BENCH_EXPECTED_LABEL or 'greet'
local probe_prefix = vim.env.NB_BENCH_PROBE_PREFIX or '    greeter.'
local definition_needle = vim.env.NB_BENCH_DEFINITION_NEEDLE or 'greeter.greet'
local definition_suffix = vim.env.NB_BENCH_DEFINITION_SUFFIX or 'Greeter.java'
local editing_repeats = tonumber(vim.env.NB_BENCH_EDITING_REPEATS) or 10
local timeout_ms = tonumber(vim.env.NB_BENCH_TIMEOUT_MS) or 120000

local failures = 0
local function fail(message)
  failures = failures + 1
  io.stdout:write(('BENCH_FAIL server=%s %s\n'):format(server, message))
end

local function emit(metric, ms)
  io.stdout:write(('BENCH server=%s metric=%s ms=%.3f\n'):format(server, metric, ms))
end

local function emit_value(metric, value)
  io.stdout:write(('BENCH server=%s metric=%s value=%s\n'):format(server, metric, tostring(value)))
end

local function open_java(path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd('noautocmd setlocal filetype=java')
  end)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  return buf
end

local client = nil
local buf = nil
local progress = nil
local indexed_at = nil

local function observe_indexed()
  if indexed_at ~= nil or server ~= 'netbeans' or client == nil or progress == nil then
    return
  end
  local st = progress.client_state(client.id)
  if st ~= nil and st.indexed == true then
    indexed_at = now_ms()
  end
end

if server == 'netbeans' then
  local activation = require('netbeans_lsp.activation')
  local plugin = require('netbeans_lsp')
  local state = require('netbeans_lsp.state')
  progress = require('netbeans_lsp.progress')
  activation.save_trust({ projects = {} })
  activation.set_trust(project_root, true)
  plugin.setup({
    profile = 'core',
    launcher = vim.env.NB_BENCH_LAUNCHER,
    jdk_home = vim.env.NB_BENCH_JDK_HOME,
    auto_install = false,
    progress = false,
    activation = { trust = true },
  })
  if plugin.config.setup_error then
    fail('setup_error=' .. tostring(plugin.config.setup_error))
  end
  buf = open_java(vim.fs.joinpath(project_root, java_rel))
  local found = vim.wait(timeout_ms, function()
    for _, c in ipairs(vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true })) do
      if progress.client_state(c.id) ~= nil then
        client = c
        return true
      end
    end
    return false
  end, 100)
  if not found or not client then
    fail('startup_timeout')
  else
    emit('startup_ms', now_ms() - t0)
    local session = state.for_client(client.id)
    if session ~= nil and session.cache_hit ~= nil then
      emit_value('cache_hit', session.cache_hit and 1 or 0)
    end
  end
else
  local cmd_string = vim.env.NB_BENCH_SERVER_CMD or ''
  if cmd_string == '' then
    fail('missing_server_cmd')
  end
  buf = open_java(vim.fs.joinpath(project_root, java_rel))
  local initialized = false
  local client_id = vim.lsp.start({
    name = server,
    cmd = vim.split(cmd_string, ' ', { trimempty = true }),
    root_dir = project_root,
    on_init = function(c)
      client = c
      initialized = true
    end,
  }, { attach = false })
  if client_id == nil then
    fail('server_did_not_start')
  else
    vim.lsp.buf_attach_client(buf, client_id)
    local ok = vim.wait(timeout_ms, function()
      return initialized
    end, 100)
    if not ok then
      fail('startup_timeout')
    else
      client = vim.lsp.get_client_by_id(client_id) or client
      emit('startup_ms', now_ms() - t0)
      -- No indexed_ms / cache_hit: generic servers expose neither signal here.
    end
  end
end

local function find_position(target_buf, needle)
  local lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  for i, line in ipairs(lines) do
    local start_index = line:find(needle, 1, true)
    if start_index then
      return i - 1, start_index - 1
    end
  end
  return nil, nil
end

local function position_params(target_buf, line, character)
  return {
    textDocument = { uri = vim.uri_from_bufnr(target_buf) },
    position = { line = line, character = character },
  }
end

local function location_uri(result)
  if type(result) ~= 'table' then
    return nil
  end
  if type(result.uri) == 'string' then
    return result.uri
  end
  if type(result.targetUri) == 'string' then
    return result.targetUri
  end
  if result[1] then
    return location_uri(result[1])
  end
  return nil
end

local function completion_labels(result)
  local labels = {}
  if type(result) ~= 'table' then
    return labels
  end
  local items = result.items or result
  if type(items) ~= 'table' then
    return labels
  end
  for _, item in ipairs(items) do
    if type(item) == 'table' and type(item.label) == 'string' then
      labels[#labels + 1] = item.label
    end
  end
  return labels
end

local function has_label(labels, wanted)
  for _, label in ipairs(labels) do
    if label == wanted or label:find(wanted, 1, true) ~= nil then
      return true
    end
  end
  return false
end

--- One untimed correctness probe. Returns (ok, finished_at_ms): the
--- timestamp is captured when the response is observed, before any
--- follow-up wait, so readiness timing includes no added delay.
local function probe_definition()
  local def_line, def_char = find_position(buf, definition_needle)
  if not def_line then
    return false, now_ms()
  end
  local dot = definition_needle:match('^[^.]*%.') or '.'
  local response = client:request_sync(
    'textDocument/definition',
    position_params(buf, def_line, (def_char or 0) + #dot + 1),
    10000,
    buf
  )
  local finished_at = now_ms()
  if not response or response.err or response.result == nil then
    return false, finished_at
  end
  local uri = location_uri(response.result)
  return type(uri) == 'string' and uri:find(definition_suffix, 1, true) ~= nil, finished_at
end

local function probe_completion(original_lines)
  local modified = vim.deepcopy(original_lines)
  table.insert(modified, #original_lines - 1, probe_prefix)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, modified)
  local response = client:request_sync(
    'textDocument/completion',
    position_params(buf, #original_lines - 2, #probe_prefix),
    10000,
    buf
  )
  local finished_at = now_ms()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, original_lines)
  if not response or response.err or response.result == nil then
    return false, finished_at
  end
  return has_label(completion_labels(response.result), expected_label), finished_at
end

local function request_timed(method, params, target_buf)
  local ms, response = bench.measure(function()
    return client:request_sync(method, params, 30000, target_buf)
  end)
  if not response or response.err or response.result == nil then
    return nil, ms
  end
  return response.result, ms
end

local function diagnostic_errors(target_buf)
  local count = 0
  for _, d in ipairs(vim.diagnostic.get(target_buf)) do
    if d.severity == vim.diagnostic.severity.ERROR then
      count = count + 1
    end
  end
  return count
end

if client and buf and failures == 0 then
  local original = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  -- Readiness probe sequence (identical for every server): poll both
  -- probes until both have answered correctly. Indexing is observed
  -- independently and never gates this sequence.
  local deadline = now_ms() + timeout_ms
  local def_ready, comp_ready = false, false
  local def_at, comp_at = nil, nil
  while now_ms() < deadline and not (def_ready and comp_ready) do
    observe_indexed()
    if not def_ready then
      def_ready, def_at = probe_definition()
    end
    observe_indexed()
    if not comp_ready then
      comp_ready, comp_at = probe_completion(original)
    end
    if not (def_ready and comp_ready) then
      vim.wait(250)
    end
  end
  observe_indexed()
  if def_ready and comp_ready then
    -- Productive endpoint: when the second correct response was observed
    -- (the later of the two probe finish timestamps, captured before any
    -- polling sleep). No fixed delay is included.
    local productive_at = math.max(def_at or 0, comp_at or 0)
    emit('productive_ms', productive_at - t0)
  else
    fail(('readiness_timeout def=%s comp=%s'):format(tostring(def_ready), tostring(comp_ready)))
  end

  -- Indexed time, independent of readiness (NetBeans only).
  if server == 'netbeans' and indexed_at == nil then
    vim.wait(timeout_ms, function()
      observe_indexed()
      return indexed_at ~= nil
    end, 100)
  end
  if server == 'netbeans' then
    if indexed_at ~= nil then
      emit('indexed_ms', indexed_at - t0)
    else
      fail('index_timeout')
    end
  end

  -- Timed latency repeats, only after readiness. Definition and
  -- completion alternate so neither is systematically first.
  if def_ready and comp_ready then
    local def_line, def_char = find_position(buf, definition_needle)
    local dot = definition_needle:match('^[^.]*%.') or '.'
    local def_col = (def_char or 0) + #dot + 1
    for i = 1, editing_repeats do
      local def_result, def_ms = request_timed(
        'textDocument/definition',
        position_params(buf, def_line, def_col),
        buf
      )
      local uri = location_uri(def_result)
      if type(uri) == 'string' and uri:find(definition_suffix, 1, true) ~= nil then
        emit('definition_ms', def_ms)
      else
        fail('definition_wrong_or_missing_' .. i)
        break
      end
      local modified = vim.deepcopy(original)
      table.insert(modified, #original - 1, probe_prefix)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, modified)
      local comp_result, comp_ms = request_timed(
        'textDocument/completion',
        position_params(buf, #original - 2, #probe_prefix),
        buf
      )
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, original)
      if has_label(completion_labels(comp_result), expected_label) then
        emit('completion_ms', comp_ms)
      else
        fail('completion_missing_' .. i)
        break
      end
      vim.wait(100)
    end
  end

  -- Diagnostics latency: error appears, then clears. First wait for the
  -- probes' diagnostics to settle to a clean baseline, so the appear
  -- predicate measures the injected error, not a stale probe error.
  local settled = vim.wait(30000, function()
    return diagnostic_errors(buf) == 0
  end, 100)
  if not settled then
    fail('diagnostics_baseline_not_clean')
  end
  local baseline = diagnostic_errors(buf)
  local broken = vim.deepcopy(original)
  table.insert(broken, #original, '  int broken = "not an int";')
  local appear_ms, appeared = bench.measure(function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, broken)
    return vim.wait(60000, function()
      return diagnostic_errors(buf) > baseline
    end, 100)
  end)
  if appeared then
    emit('diagnostics_appear_ms', appear_ms)
  else
    fail('diagnostics_never_appeared')
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, original)
  if appeared then
    local clear_ms, cleared = bench.measure(function()
      return vim.wait(60000, function()
        return diagnostic_errors(buf) <= baseline
      end, 100)
    end)
    if cleared then
      emit('diagnostics_clear_ms', clear_ms)
    else
      fail('diagnostics_never_cleared')
    end
  end
end

-- Clean shutdown is part of the run contract: a warm cohort is only
-- reusable if the measured (and pre-warm) clients actually exited.
if client ~= nil then
  pcall(function()
    client:stop(3000)
  end)
  local stopped = vim.wait(10000, function()
    if vim.lsp.get_client_by_id(client.id) ~= nil then
      return false
    end
    if server == 'netbeans' then
      local state = require('netbeans_lsp.state')
      if state.for_client(client.id) ~= nil then
        return false
      end
    end
    return true
  end, 100)
  if not stopped then
    fail('shutdown_timeout')
  end
end

io.stdout:write(('BENCH_DONE server=%s failures=%d\n'):format(server, failures))
if failures == 0 then
  vim.cmd('qa!')
else
  vim.cmd('cq!')
end
