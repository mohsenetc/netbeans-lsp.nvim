--- Bottom run-output panel.
---
--- A real bottom split (10 rows expanded: pinned winbar + 9 log rows).
--- Logs are retained in module state (bounded), so closing the panel never
--- stops a run and reopening restores its output. Callers identify each launch
--- with the run id returned by start_run(); late output from an older run only
--- updates that run's retained log.

local M = {}

M.HEIGHT = 10
M.MAX_LINES = 2000
M.MAX_RUNS = 8
M.MAX_PARTIAL = 8192

local CLICK_FN = 'netbeans_lsp_run_panel_winbar_click'

local state = {
  runs = {},
  by_id = {},
  next_id = 0,
  current = nil,
  win = nil,
  buf = nil,
  minimized = false,
  follow = true,
  saved_line = nil,
  rendering = false,
  render_scheduled = false,
  render_count = 0,
}

local function valid_win()
  return type(state.win) == 'number'
    and vim.api.nvim_win_is_valid(state.win)
    and type(state.buf) == 'number'
    and vim.api.nvim_buf_is_valid(state.buf)
end

local function current_run()
  return state.current and state.by_id[state.current] or nil
end

--- @param id integer|nil
--- @return table|nil
function M.current_run(id)
  if id == nil then
    return current_run()
  end
  return state.by_id[id]
end

local function trim_lines(run)
  local overflow = #run.lines - M.MAX_LINES
  if overflow <= 0 then
    return
  end
  local kept = {}
  for i = overflow + 1, #run.lines do
    kept[#kept + 1] = run.lines[i]
  end
  run.lines = kept
end

local function prune_runs()
  while #state.runs > M.MAX_RUNS do
    local drop = nil
    for i, run in ipairs(state.runs) do
      if not run.active and run.id ~= state.current then
        drop = i
        break
      end
    end
    if not drop then
      for i, run in ipairs(state.runs) do
        if run.id ~= state.current then
          drop = i
          break
        end
      end
    end
    if not drop then
      break
    end
    local removed = table.remove(state.runs, drop)
    state.by_id[removed.id] = nil
  end
end

local function winbar_text(text)
  return (tostring(text):gsub('[%%\r\n]', function(ch)
    if ch == '%' then
      return '%%'
    end
    return ' '
  end))
end

local function build_winbar(run)
  local control = state.minimized and '[+]' or '[-]'
  local name = winbar_text(run and run.name or 'No run')
  local status = winbar_text(run and run.status or 'idle')
  return ('%%1@v:lua.%s@%s%%X %%2@v:lua.%s@[x]%%X %%3@v:lua.%s@[■ Stop]%%X  %%<%s - %s'):format(
    CLICK_FN,
    control,
    CLICK_FN,
    CLICK_FN,
    name,
    status
  )
end

local function paint_winbar()
  if valid_win() then
    vim.wo[state.win].winbar = build_winbar(current_run())
  end
end

local function render()
  if not valid_win() then
    return
  end
  paint_winbar()
  if state.minimized then
    return
  end
  local win, buf = state.win, state.buf
  local run = current_run()
  local lines = {}
  if run then
    for _, line in ipairs(run.lines) do
      lines[#lines + 1] = line
    end
    if run.partial ~= '' then
      lines[#lines + 1] = run.partial
    end
  end
  local previous_line = vim.api.nvim_win_get_cursor(win)[1]
  state.rendering = true
  state.render_count = state.render_count + 1
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  local total = vim.api.nvim_buf_line_count(buf)
  if state.follow then
    vim.api.nvim_win_set_cursor(win, { total, 0 })
  else
    vim.api.nvim_win_set_cursor(win, { math.max(1, math.min(previous_line, total)), 0 })
  end
  state.rendering = false
end

local function schedule_render()
  if state.render_scheduled then
    return
  end
  state.render_scheduled = true
  vim.schedule(function()
    state.render_scheduled = false
    if not valid_win() then
      return
    end
    if state.minimized then
      paint_winbar()
    else
      render()
    end
  end)
end

local function stop_selected_run()
  local ok, commands = pcall(require, 'netbeans_lsp.commands')
  if not ok or type(commands.run_stop) ~= 'function' then
    vim.notify('NetBeans LSP: stop action unavailable', vim.log.levels.WARN)
    return 0
  end
  return commands.run_stop()
end

local function bind(buf)
  local opts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set('n', 'm', function()
    M.toggle_minimize()
  end, vim.tbl_extend('force', opts, { desc = 'Minimize/restore run panel' }))
  vim.keymap.set('n', '<S-F5>', function()
    stop_selected_run()
  end, vim.tbl_extend('force', opts, { desc = 'Stop selected run' }))
  vim.keymap.set('n', '<CR>', function()
    if state.minimized then
      M.restore()
    end
  end, vim.tbl_extend('force', opts, { desc = 'Restore run panel' }))
  vim.keymap.set('n', 'q', function()
    M.close()
  end, vim.tbl_extend('force', opts, { desc = 'Close run panel without stopping' }))
  vim.keymap.set('n', 'G', function()
    M.follow()
  end, vim.tbl_extend('force', opts, { desc = 'Follow run output' }))
  vim.keymap.set('n', 'gg', function()
    M.scroll(-math.huge)
  end, vim.tbl_extend('force', opts, { desc = 'Scroll run output to top' }))
  for _, lhs in ipairs({ 'k', '<Up>', '<C-y>' }) do
    vim.keymap.set('n', lhs, function()
      M.scroll(-1)
    end, opts)
  end
  for _, lhs in ipairs({ 'j', '<Down>', '<C-e>' }) do
    vim.keymap.set('n', lhs, function()
      M.scroll(1)
    end, opts)
  end
  vim.keymap.set('n', '<C-d>', function()
    M.scroll(math.max(1, math.floor(vim.api.nvim_win_get_height(state.win) / 2)))
  end, opts)
  vim.keymap.set('n', '<C-u>', function()
    M.scroll(-math.max(1, math.floor(vim.api.nvim_win_get_height(state.win) / 2)))
  end, opts)
  vim.keymap.set('n', '<ScrollWheelDown>', function()
    M.scroll(3)
  end, opts)
  vim.keymap.set('n', '<ScrollWheelUp>', function()
    M.scroll(-3)
  end, opts)
  vim.api.nvim_create_autocmd('CursorMoved', {
    buffer = buf,
    callback = function()
      if state.rendering or state.minimized or not valid_win() then
        return
      end
      if vim.api.nvim_get_current_win() ~= state.win then
        return
      end
      state.follow = vim.api.nvim_win_get_cursor(state.win)[1] >= vim.api.nvim_buf_line_count(state.buf)
    end,
  })
end

--- Winbar click handler (@v:lua function names cannot contain module accessors).
--- 1 toggles minimize/restore; 2 closes the panel without stopping the run;
--- 3 stops the selected run through the shared stop command.
_G[CLICK_FN] = function(minwid, _, button)
  if button ~= nil and button ~= 'l' then
    return
  end
  if minwid == 1 then
    M.toggle_minimize()
  elseif minwid == 2 then
    M.close()
  elseif minwid == 3 then
    stop_selected_run()
  end
end

--- Create a new run and select it. Does not open the panel by itself.
--- @param name string|nil
--- @return integer id
function M.start_run(name)
  state.next_id = state.next_id + 1
  local id = state.next_id
  local run = {
    id = id,
    name = type(name) == 'string' and name ~= '' and name or ('Run ' .. id),
    lines = {},
    partial = '',
    status = 'running',
    active = true,
  }
  state.runs[#state.runs + 1] = run
  state.by_id[id] = run
  state.current = id
  state.follow = true
  state.saved_line = nil
  prune_runs()
  if valid_win() then
    render()
  end
  return id
end

--- Update a run's visible status (for example "compiling", "launching",
--- "running", "failed") without finishing the run.
--- @param id integer
--- @param status string
--- @return boolean updated
function M.set_status(id, status)
  local run = state.by_id[id]
  if not run or not run.active or type(status) ~= 'string' or status == '' then
    return false
  end
  run.status = status
  if id == state.current then
    schedule_render()
  end
  return true
end

--- Append a streamed chunk to one run. Handles partial lines and arbitrary
--- chunk boundaries; late chunks for older runs stay scoped to that run.
--- Redraws are coalesced into one scheduled render per event-loop turn.
--- @param id integer
--- @param data string|string[]
function M.append(id, data)
  if type(data) == 'table' then
    data = table.concat(data, '\n')
  end
  if type(data) ~= 'string' or data == '' then
    return
  end
  local run = state.by_id[id]
  if not run then
    return
  end
  local combined = (run.partial .. data):gsub('\r\n', '\n')
  local start = 1
  while true do
    local nl = combined:find('\n', start, true)
    if not nl then
      run.partial = combined:sub(start)
      break
    end
    local line = combined:sub(start, nl - 1)
    if line:sub(-1) == '\r' then
      line = line:sub(1, -2)
    end
    run.lines[#run.lines + 1] = line
    start = nl + 1
  end
  if #run.partial > M.MAX_PARTIAL then
    run.partial = run.partial:sub(-M.MAX_PARTIAL)
  end
  trim_lines(run)
  if id == state.current then
    schedule_render()
  end
end

--- Mark a run finished and flush its partial trailing line.
--- @param id integer
--- @param status string|integer|nil
--- @return boolean changed
function M.finish(id, status)
  local run = state.by_id[id]
  if not run or not run.active then
    return false
  end
  run.active = false
  if type(status) == 'number' then
    status = 'exit ' .. status
  elseif type(status) ~= 'string' or status == '' then
    status = 'done'
  end
  run.status = status
  if run.partial ~= '' then
    local line = run.partial:gsub('\r$', '')
    run.lines[#run.lines + 1] = line
    run.partial = ''
    trim_lines(run)
  end
  if id == state.current then
    schedule_render()
  end
  return true
end

--- Show/reopen the panel, or select a specific retained run.
--- Never steals focus from the current window.
--- @param run_id integer|nil
--- @return integer|nil win
--- @return integer|nil buf
function M.open(run_id)
  if run_id ~= nil then
    if not state.by_id[run_id] then
      return nil, nil
    end
    if state.current ~= run_id then
      state.current = run_id
      state.follow = true
      state.saved_line = nil
    end
  end
  if not valid_win() then
    state.win, state.buf = nil, nil
    local buf = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, buf, 'netbeans-lsp.nvim://run')
    vim.bo[buf].buftype = 'nofile'
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = 'netbeans-lsp.nvim-run'
    local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
      split = 'below',
      win = -1,
      height = M.HEIGHT,
    })
    if not ok or not win then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      return nil, nil
    end
    state.win, state.buf = win, buf
    state.minimized = false
    state.follow = true
    state.saved_line = nil
    vim.wo[win].winfixheight = true
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = 'no'
    vim.wo[win].foldcolumn = '0'
    vim.wo[win].list = false
    vim.wo[win].cursorline = false
    vim.wo[win].statusline = ' '
    paint_winbar()
    vim.api.nvim_win_set_height(win, M.HEIGHT)
    bind(buf)
    local function cleanup_owned()
      if state.win ~= win and state.buf ~= buf then
        return
      end
      state.win, state.buf = nil, nil
      state.minimized = false
      state.saved_line = nil
    end
    vim.api.nvim_create_autocmd('WinClosed', {
      pattern = tostring(win),
      once = true,
      callback = function()
        if state.win == win then
          cleanup_owned()
        end
      end,
    })
    vim.api.nvim_create_autocmd('BufWipeout', {
      buffer = buf,
      once = true,
      callback = function()
        if state.buf ~= buf then
          return
        end
        local owned_win = state.win
        cleanup_owned()
        if owned_win and vim.api.nvim_win_is_valid(owned_win) then
          pcall(vim.api.nvim_win_close, owned_win, true)
        end
      end,
    })
    render()
  elseif state.minimized then
    state.follow = true
    state.saved_line = nil
    M.restore()
  else
    render()
  end
  return state.win, state.buf
end

--- Close the visible panel without clearing retained logs or stopping any run.
--- @return boolean closed
function M.close()
  if not valid_win() then
    state.win, state.buf = nil, nil
    state.minimized = false
    state.saved_line = nil
    return false
  end
  local win = state.win
  state.win, state.buf = nil, nil
  state.minimized = false
  state.saved_line = nil
  pcall(vim.api.nvim_win_close, win, true)
  return true
end

--- Collapse the panel to its single clickable status row (winbar only).
--- @return boolean minimized
function M.minimize()
  if not valid_win() then
    return false
  end
  if not state.minimized then
    if vim.api.nvim_win_get_height(state.win) > 1 then
      state.saved_line = vim.api.nvim_win_get_cursor(state.win)[1]
    end
    state.minimized = true
    local keep_focus = vim.api.nvim_get_current_win() == state.win
    local other_win
    if keep_focus then
      for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if candidate ~= state.win and vim.api.nvim_win_is_valid(candidate) then
          other_win = candidate
          break
        end
      end
      if other_win then
        vim.api.nvim_set_current_win(other_win)
      end
    end
    -- Temporarily allow a zero-text-height window so only the winbar row
    -- remains. Restore the user's global option immediately; nothing persists
    -- while minimized, so external closes cannot leak it.
    local old_winminheight = vim.o.winminheight
    if old_winminheight ~= 0 then
      vim.o.winminheight = 0
    end
    local ok, err = pcall(vim.api.nvim_win_set_height, state.win, 1)
    vim.o.winminheight = old_winminheight
    if not ok then
      error(err)
    end
    if keep_focus and other_win and vim.api.nvim_win_is_valid(state.win) then
      pcall(vim.api.nvim_set_current_win, state.win)
    end
    paint_winbar()
  end
  return true
end

--- Restore the panel to its 10-line height.
--- @return boolean restored
function M.restore()
  if not valid_win() then
    return M.open() ~= nil
  end
  if state.minimized then
    state.minimized = false
    vim.api.nvim_win_set_height(state.win, M.HEIGHT)
    render()
    if not state.follow and state.saved_line then
      local last = vim.api.nvim_buf_line_count(state.buf)
      pcall(vim.api.nvim_win_set_cursor, state.win, { math.max(1, math.min(state.saved_line, last)), 0 })
    end
    state.saved_line = nil
  end
  return true
end

function M.toggle_minimize()
  if state.minimized then
    return M.restore()
  end
  return M.minimize()
end

--- Follow the tail again.
--- @return boolean following
function M.follow()
  if not valid_win() or state.minimized then
    return false
  end
  state.follow = true
  vim.api.nvim_win_set_cursor(state.win, { vim.api.nvim_buf_line_count(state.buf), 0 })
  return true
end

--- Scroll the log cursor by `delta` lines (negative = older output).
--- Reaching the last line resumes follow.
--- @param delta integer|number
--- @return boolean follow
function M.scroll(delta)
  if not valid_win() or state.minimized or type(delta) ~= 'number' then
    return false
  end
  local last = vim.api.nvim_buf_line_count(state.buf)
  local current = vim.api.nvim_win_get_cursor(state.win)[1]
  local target
  if delta == math.huge then
    target = last
  elseif delta == -math.huge then
    target = 1
  else
    target = current + math.floor(delta)
  end
  target = math.max(1, math.min(target, last))
  vim.api.nvim_win_set_cursor(state.win, { target, 0 })
  state.follow = target >= last
  return state.follow
end

--- @return boolean
function M.is_open()
  return valid_win()
end

--- @return boolean
function M.is_minimized()
  return valid_win() and state.minimized or false
end

--- @return boolean
function M.is_following()
  return state.follow == true
end

--- Retained text for one run (complete lines plus any partial line).
--- @param id integer|nil
--- @return string
function M.log_text(id)
  local run = state.by_id[id or state.current]
  if not run then
    return ''
  end
  local out = {}
  for _, line in ipairs(run.lines) do
    out[#out + 1] = line
  end
  if run.partial ~= '' then
    out[#out + 1] = run.partial
  end
  return table.concat(out, '\n')
end

--- Test/support access to panel state.
function M._state()
  return state
end

return M
