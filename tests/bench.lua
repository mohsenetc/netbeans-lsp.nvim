--- Milestone 2.5 unit checks for netbeans_lsp.bench (pure helpers).
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/bench.lua

local bench = require('netbeans_lsp.bench')

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local function check_true(name, value)
  check(name, value == true, true)
end

-- stats ---------------------------------------------------------------------
local empty = bench.stats({})
check('empty stats count', empty.count, 0)
check('empty stats median nil', empty.median, nil)
check('empty stats p95 nil', empty.p95, nil)
check('nil stats count', bench.stats(nil).count, 0)

local one = bench.stats({ 42 })
check('single median', one.median, 42)
check('single p95', one.p95, 42)
check('single range', one.range, 0)

local even = bench.stats({ 10, 30, 20, 40 })
check('even count', even.count, 4)
check('even median averages middle pair', even.median, 25)
check('even min', even.min, 10)
check('even max', even.max, 40)
check('even range', even.range, 30)
check('p95 nearest-rank n=4 is max', even.p95, 40)

local odd = bench.stats({ 5, 1, 9, 3, 7 })
check('odd median', odd.median, 5)

-- p95 nearest-rank: for n=20, rank = ceil(0.95*20)=19 -> 19th smallest.
local twenty = {}
for i = 1, 20 do
  twenty[#twenty + 1] = i * 10
end
check('p95 n=20 nearest rank', bench.stats(twenty).p95, 190)
check('median n=20', bench.stats(twenty).median, 105)

-- Non-numeric entries are dropped, not coerced to 0.
local mixed = bench.stats({ 100, 'x', 300 })
check('mixed drops non-numeric', mixed.count, 2)
check('mixed median', mixed.median, 200)

-- summarize_runs ------------------------------------------------------------
local summary = bench.summarize_runs({
  { server = 'netbeans', metric = 'completion_ms', ms = 10 },
  { server = 'netbeans', metric = 'completion_ms', ms = 30 },
  { server = 'netbeans', metric = 'completion_ms', ms = 20 },
  { server = 'netbeans', metric = 'startup_ms', ms = 5000 },
  { server = 'jdtls', metric = 'completion_ms', ms = 7 },
  { server = 'jdtls', metric = 'completion_ms', ms = nil }, -- failure record: ignored
  { server = 'jdtls', metric = 'completion_ms' }, -- missing ms: ignored
  { metric = 'orphan', ms = 1 }, -- missing server: ignored
  'not-a-table',
})
check('grouped netbeans completion count', summary.netbeans.completion_ms.count, 3)
check('grouped netbeans completion median', summary.netbeans.completion_ms.median, 20)
check('grouped jdtls ignores failures', summary.jdtls.completion_ms.count, 1)
check('grouped servers sorted', table.concat(bench.sorted_servers(summary), ','), 'jdtls,netbeans')
check('grouped metrics sorted', table.concat(bench.sorted_metrics(summary), ','), 'completion_ms,startup_ms')
check('empty summary servers', #bench.sorted_servers(nil), 0)

-- format_table --------------------------------------------------------------
local rendered = bench.format_table(summary, { 'intellij' })
check_true('table header present', rendered:find('| Server | Metric |', 1, true) ~= nil)
check_true('table has netbeans completion row', rendered:find('| netbeans | completion_ms | 3 | 20.0 ms |', 1, true) ~= nil)
check_true('table marks unavailable server', rendered:find('| intellij | (all) | 0 | UNAVAILABLE |', 1, true) ~= nil)
check_true('empty summary renders header only', bench.format_table({}):find('median', 1, true) ~= nil)

-- Non-latency metrics carry their own units, not ms.
local units_summary = bench.summarize_runs({
  { server = 'netbeans', metric = 'ide_files', ms = 0 },
  { server = 'netbeans', metric = 'cache_kib', ms = 17232 },
  { server = 'netbeans', metric = 'cache_hit', ms = 1 },
})
local units_rendered = bench.format_table(units_summary)
check_true('ide_files unit is count', units_rendered:find('| netbeans | ide_files | 1 | 0.0 count |', 1, true) ~= nil)
check_true('cache_kib unit is KiB', units_rendered:find('| netbeans | cache_kib | 1 | 17232.0 KiB |', 1, true) ~= nil)
check_true('cache_hit unit is hit', units_rendered:find('| netbeans | cache_hit | 1 | 1.0 hit |', 1, true) ~= nil)

-- collect_env / format_env --------------------------------------------------
local env = bench.collect_env({
  nvim = '9.9.9-test',
  uname = { sysname = 'Darwin', machine = 'arm64' },
  java_version = 'openjdk version "21" 2024',
})
check('env nvim override', env.nvim, '9.9.9-test')
check('env platform key', env.platform_key, 'mac-aarch64')
check('env java override', env.java, 'openjdk version "21" 2024')
local formatted = bench.format_env(env)
check_true('env formatted contains nvim', formatted:find('nvim=9.9.9-test', 1, true) ~= nil)
check_true('env formatted contains java', formatted:find('java=openjdk version "21" 2024', 1, true) ~= nil)

local env_unknown = bench.collect_env({
  uname = { sysname = 'Linux', machine = 'x86_64' },
  java_version = function()
    return nil
  end,
})
check('env java unknown when probe nil', env_unknown.java, 'unknown')
check('env linux key', env_unknown.platform_key, 'linux-x86_64')

-- Extra caller keys render sorted after the fixed keys.
local env_extra = bench.format_env({ nvim = '1', os = 'Darwin', arch = 'aarch64', platform_key = 'mac-aarch64', java = 'unknown', zeta = 'z', alpha = 'a' })
local alpha_at = env_extra:find('alpha=a', 1, true)
local zeta_at = env_extra:find('zeta=z', 1, true)
check_true('env extra keys sorted', alpha_at ~= nil and zeta_at ~= nil and alpha_at < zeta_at)

-- measure -------------------------------------------------------------------
local ticks = { 1000, 1250 }
local tick_index = 0
local clock = function()
  tick_index = tick_index + 1
  return ticks[tick_index]
end
local elapsed, result = bench.measure(function()
  return 'done'
end, clock)
check('measure elapsed', elapsed, 250)
check('measure result passes through', result, 'done')

-- Backwards clock never reports negative time.
local backwards = bench.measure(function() end, function()
  return 0
end)
-- (constant clock -> 0 elapsed, still non-negative)
check('measure constant clock', backwards, 0)

-- Default clock is hrtime-based: a real blocking sleep must measure >0.
-- (vim.uv.now() would report ~0 here because the loop never advances.)
local slept_ms = bench.measure(function()
  vim.uv.sleep(35)
end)
check_true('default clock measures blocking sleep', slept_ms >= 25)

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
