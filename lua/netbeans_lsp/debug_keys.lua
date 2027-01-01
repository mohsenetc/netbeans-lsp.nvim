local M = {}
local owned = {}
local api = vim.api

local function clear(buf)
  if owned[buf] and api.nvim_buf_is_loaded(buf) then
    api.nvim_buf_call(buf, function()
      for lhs, callback in pairs(owned[buf]) do
        if vim.fn.maparg(lhs, 'n', false, true).callback == callback then
          vim.keymap.del('n', lhs, { buffer = buf })
        end
      end
    end)
  end
  owned[buf] = nil
end

function M.setup(cfg)
  local group = api.nvim_create_augroup('NbDebugKeys', { clear = true })
  for buf in pairs(owned) do clear(buf) end
  if not cfg or not vim.tbl_get(cfg, 'features', 'dap') or not vim.tbl_get(cfg, 'dap', 'preset') then
    return
  end
  local ok, dap = pcall(require, 'dap')
  if not ok then
    vim.notify('netbeans-lsp.nvim: install nvim-dap to use debug shortcuts.', vim.log.levels.WARN)
    return
  end
  local keys = {
    { '<F5>', 'Start or continue', function()
      if dap.session() then dap.continue() else vim.cmd.NbDebug() end
    end },
    { '<S-F5>', 'Stop selected run', function()
      local ok, commands = pcall(require, 'netbeans_lsp.commands')
      if ok and type(commands.run_stop) == 'function' then
        commands.run_stop()
      else
        vim.notify('NetBeans LSP: stop action unavailable', vim.log.levels.WARN)
      end
    end },
    { '<F1>', 'Step into', dap.step_into },
    { '<F2>', 'Step over', dap.step_over },
    { '<F3>', 'Step out', dap.step_out },
    { '<F9>', 'Toggle breakpoint', dap.toggle_breakpoint },
    { '<leader>db', 'Conditional breakpoint', function()
      vim.ui.input({ prompt = 'Breakpoint condition: ' }, function(value)
        if value and value ~= '' then dap.set_breakpoint(value) end
      end)
    end },
    { '<leader>dr', 'Open REPL', dap.repl.open },
    { '<leader>dl', 'Run last', dap.run_last },
    { '<leader>dj', 'Debug Java main', function() vim.cmd.NbDebug() end },
    { '<leader>dt', 'Debug Java test', function() vim.cmd.NbDebugTest() end },
  }
  if cfg.dap.ui then
    keys[#keys + 1] = { '<leader>du', 'Toggle UI', function()
      local found, ui = pcall(require, 'dapui')
      if found then ui.toggle() else vim.notify('netbeans-lsp.nvim: install and configure nvim-dap-ui.', vim.log.levels.WARN) end
    end }
  end

  local reported = {}
  local function attach(buf)
    clear(buf)
    if vim.bo[buf].filetype ~= 'java' then return end
    local skipped = {}
    owned[buf] = {}
    api.nvim_buf_call(buf, function()
      for _, key in ipairs(keys) do
        local lhs, desc, action = unpack(key)
        if vim.fn.mapcheck(lhs, 'n') == '' then
          local callback = function() action() end
          vim.keymap.set('n', lhs, callback, { buffer = buf, desc = 'Debug: ' .. desc })
          owned[buf][lhs] = callback
        elseif not reported[lhs] then
          reported[lhs] = true
          table.insert(skipped, lhs)
        end
      end
    end)
    if #skipped > 0 then
      vim.notify('netbeans-lsp.nvim: kept existing mappings for ' .. table.concat(skipped, ', '), vim.log.levels.WARN)
    end
  end
  api.nvim_create_autocmd('FileType', { group = group, callback = function(ev) attach(ev.buf) end })
  api.nvim_create_autocmd('BufWipeout', { group = group, callback = function(ev) owned[ev.buf] = nil end })
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == 'java' then attach(buf) end
  end
end

return M
