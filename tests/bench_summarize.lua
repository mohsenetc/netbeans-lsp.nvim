--- Summarize raw benchmark records (TSV: server mode rep metric value)
--- into the Markdown table defined by netbeans_lsp.bench.
--- Run with:
---   NB_BENCH_RAW=/path/raw.tsv NB_BENCH_UNAVAILABLE=jdtls,intellij \
---     nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/bench_summarize.lua

local bench = require('netbeans_lsp.bench')

local raw_path = vim.env.NB_BENCH_RAW or ''
local records = {}

if raw_path ~= '' and vim.fn.filereadable(raw_path) == 1 then
  for _, line in ipairs(vim.fn.readfile(raw_path)) do
    local server, mode, _rep, metric, value = line:match('^([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]+)\t([^\t]+)$')
    if server then
      records[#records + 1] = {
        server = server .. '-' .. mode,
        metric = metric,
        ms = tonumber(value),
      }
    end
  end
end

local unavailable = {}
for token in tostring(vim.env.NB_BENCH_UNAVAILABLE or ''):gmatch('[^,]+') do
  unavailable[#unavailable + 1] = token
end

io.stdout:write(bench.format_table(bench.summarize_runs(records), unavailable))
vim.cmd('qa!')
