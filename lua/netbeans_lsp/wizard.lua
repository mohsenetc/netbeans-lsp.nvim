local config = require('netbeans_lsp.config')
local api = vim.api
local M = {}
local window

function M.close()
  if window and api.nvim_win_is_valid(window) then api.nvim_win_close(window, true) end
  window = nil
end

local function save(path, values)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local tmp = path .. '.' .. vim.fn.getpid() .. '.tmp'
  if vim.fn.writefile({ vim.json.encode(values) }, tmp, 's') ~= 0 then error('Cannot write ' .. tmp) end
  local ok, err = vim.uv.fs_rename(tmp, path)
  if not ok then
    vim.uv.fs_unlink(tmp)
    error(err)
  end
end

function M.open(opts, cfg, saved, apply)
  if cfg.wizard == false then
    vim.notify('netbeans-lsp.nvim: remove wizard = false to use :NbSetup.', vim.log.levels.INFO)
    return
  end
  if window and api.nvim_win_is_valid(window) then
    api.nvim_set_current_win(window)
    return
  end
  local found = require('netbeans_lsp.installer').find_launcher(cfg, {})
  local server = require('netbeans_lsp.jdk').resolve_server(cfg)
  local runtime = {
    netbeans = found and 'found' or cfg.netbeans.version,
    jdk = server.home and ('found Java ' .. server.major) or ('server ' .. (cfg.jdk.server_major or 21)),
  }
  local fields = config.wizard_fields
  local values = {}
  for _, field in ipairs(fields) do
    local section, key = field[1], field[2]
    local value = cfg[section][key]
    if key == 'auto_install' and cfg.auto_install == false then value = false end
    if key == 'preset' and not saved and cfg.dap.enabled and not config.locked(opts, field) then value = true end
    values[section .. '.' .. key] = value
  end

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  local width = math.min(59, vim.o.columns - 4)
  local height = math.min(13, vim.o.lines - 4)
  window = api.nvim_open_win(buf, true, {
    relative = 'editor', border = 'rounded', style = 'minimal',
    title = ' NetBeans LSP setup ', title_pos = 'center',
    width = math.max(1, width), height = math.max(1, height),
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1),
  })
  vim.wo[window].cursorline = true
  vim.wo[window].wrap = false
  local ns = api.nvim_create_namespace('nb-setup')
  local rows, last_row = {}, 0
  local function render()
    local lines = {}
    local headings = { [1] = 'Build tools', [3] = 'Runtime', [5] = 'Debugging' }
    for i, field in ipairs(fields) do
      if headings[i] then table.insert(lines, ' ' .. headings[i]) end
      local section, key = field[1], field[2]
      local checked = values[section .. '.' .. key]
      local note = runtime[section] or ''
      if config.locked(opts, field) then note = 'set in Lua'
      elseif section == 'dap' and key ~= 'enabled' and not values['dap.enabled'] then note = 'inactive' end
      table.insert(lines, ('   [%s] %-31s %s'):format(checked and 'x' or ' ', field[3], note))
      rows[#lines] = field
    end
    last_row = #lines
    vim.list_extend(lines, { '', '   Space toggle    Enter install & apply    q cancel', '   j/k or arrows to move' })
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for row = 1, last_row do
      local text = lines[row]
      local group = rows[row] and (text:find('[x]', 1, true) and 'DiagnosticOk' or 'Comment') or 'Title'
      api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { end_col = rows[row] and 6 or #text, hl_group = group })
    end
  end
  local function map(key, action)
    vim.keymap.set('n', key, action, { buffer = buf, silent = true, nowait = true })
  end
  local function move(step)
    local row = api.nvim_win_get_cursor(window)[1]
    repeat row = (row - 1 + step) % last_row + 1 until rows[row]
    api.nvim_win_set_cursor(window, { row, 4 })
  end
  for _, key in ipairs({ 'j', '<Down>' }) do map(key, function() move(1) end) end
  for _, key in ipairs({ 'k', '<Up>' }) do map(key, function() move(-1) end) end
  map('<Space>', function()
    local field = rows[api.nvim_win_get_cursor(window)[1]]
    if not field or config.locked(opts, field) then return end
    local id = field[1] .. '.' .. field[2]
    values[id] = not values[id]
    render()
  end)
  map('q', M.close)
  map('<Esc>', M.close)
  map('<CR>', function()
    local choices = vim.empty_dict()
    for _, field in ipairs(fields) do
      local id = field[1] .. '.' .. field[2]
      if config.locked(opts, field) then
        if saved then choices[id] = saved[id] end
      else
        choices[id] = values[id]
      end
    end
    local ok, err = pcall(save, config.preferences_path(cfg.profile), choices)
    if not ok then
      vim.notify('netbeans-lsp.nvim: ' .. tostring(err), vim.log.levels.ERROR)
      return
    end
    M.close()
    apply()
    vim.notify('netbeans-lsp.nvim: setup saved. Restart Neovim for changed dependencies or running servers.')
  end)
  render()
  api.nvim_win_set_cursor(window, { 2, 4 })
end

return M
