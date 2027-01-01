--- Focused Run panel checks.
--- Run with isolated state, e.g.:
---   TMP=$(mktemp -d); XDG_CONFIG_HOME=$TMP/c XDG_DATA_HOME=$TMP/d \
---   XDG_STATE_HOME=$TMP/s XDG_CACHE_HOME=$TMP/x NVIM_LOG_FILE=$TMP/nvim.log \
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/run_panel.lua

local panel = require('netbeans_lsp.run_panel')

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

local function contains(name, text, needle)
  check_true(name, type(text) == 'string' and text:find(needle, 1, true) ~= nil)
end

local function buffer_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function flush()
  vim.wait(1000, function()
    return not panel._state().render_scheduled
  end, 5)
end

local function rendered_winbar(win)
  local raw = vim.wo[win].winbar
  local ok, res = pcall(vim.api.nvim_eval_statusline, raw, { winid = win, use_winbar = true })
  return ok and type(res) == 'table' and res.str or raw
end

local function rendered_winbar_at_width(win, width)
  local raw = vim.wo[win].winbar
  local ok, res = pcall(vim.api.nvim_eval_statusline, raw, {
    winid = win,
    use_winbar = true,
    maxwidth = width,
  })
  return ok and type(res) == 'table' and res.str or raw
end

local function click_winbar(minwid, button)
  _G.netbeans_lsp_run_panel_winbar_click(minwid, 1, button or 'l', '')
end

local function press(buf, lhs)
  local callback
  vim.api.nvim_buf_call(buf, function()
    callback = vim.fn.maparg(lhs, 'n', false, true).callback
  end)
  check_true('mapping exists for ' .. lhs, type(callback) == 'function')
  if callback then
    callback()
  end
end

local orig_win = vim.api.nvim_get_current_win()
local function focus_original()
  if vim.api.nvim_win_is_valid(orig_win) then
    vim.api.nvim_set_current_win(orig_win)
  end
end

-- Open as a real bottom split with pinned clickable winbar, preserving focus ---
local first = panel.start_run('PetClinic')
local win, buf = panel.open()
check_true('panel opens', win ~= nil and vim.api.nvim_win_is_valid(win))
check_true('panel buffer exists', buf ~= nil and vim.api.nvim_buf_is_valid(buf))
check('open preserves focus', vim.api.nvim_get_current_win(), orig_win)
local config = vim.api.nvim_win_get_config(win)
check('panel is a normal split, not a float', config.relative, '')
check('panel opens below', config.split, 'below')
check('normal panel height', vim.api.nvim_win_get_height(win), 10)
check('normal panel width', vim.api.nvim_win_get_width(win), vim.o.columns)
local info = vim.fn.getwininfo(win)[1]
check('normal text height excludes winbar', info.height, 9)
check('normal winbar visible', info.winbar, 1)
local pos = vim.api.nvim_win_get_position(win)
check('panel sits at bottom', pos[1] + vim.api.nvim_win_get_height(win) + info.status_height, vim.o.lines - vim.o.cmdheight)
local raw_winbar = vim.wo[win].winbar
contains('winbar uses click handler for minimize', raw_winbar, '%1@v:lua.netbeans_lsp_run_panel_winbar_click@[-]%X')
contains('winbar uses click handler for close', raw_winbar, '%2@v:lua.netbeans_lsp_run_panel_winbar_click@[x]%X')
contains('winbar uses click handler for stop', raw_winbar, '%3@v:lua.netbeans_lsp_run_panel_winbar_click@[■ Stop]%X')
local winbar_text = rendered_winbar(win)
contains('rendered winbar has minimize control', winbar_text, '[-]')
contains('rendered winbar has close control', winbar_text, '[x]')
contains('rendered winbar has stop control', winbar_text, '[■ Stop]')
contains('rendered winbar has run name', winbar_text, 'PetClinic')
contains('rendered winbar starts running', winbar_text, 'running')

-- Status changes reflect real state in the pinned winbar ----------------------
check_true('set_status compiling accepted', panel.set_status(first, 'compiling'))
flush()
contains('status shows compiling', rendered_winbar(win), 'PetClinic - compiling')
panel.set_status(first, 'launching')
flush()
contains('status shows launching', rendered_winbar(win), 'PetClinic - launching')
panel.set_status(first, 'running')
flush()
contains('status shows running', rendered_winbar(win), 'PetClinic - running')
check('set_status unknown run ignored', panel.set_status(99999, 'compiling'), false)
check('set_status empty ignored', panel.set_status(first, ''), false)

-- Partial chunks and cross-chunk CRLF; output starts at buffer line 1 ----------
panel.append(first, 'Hel')
flush()
local lines = buffer_lines(buf)
check('partial line rendered live', lines[1], 'Hel')
check('no header line in buffer', #lines, 1)
panel.append(first, 'lo\nwor')
flush()
lines = buffer_lines(buf)
check('complete line joined from partial', lines[1], 'Hello')
check('partial second line rendered live', lines[2], 'wor')
panel.append(first, 'ld\r')
panel.append(first, '\nnext\r\n')
flush()
lines = buffer_lines(buf)
check('cross-chunk CRLF line', lines[2], 'world')
check('CRLF final line', lines[3], 'next')
check('partial cleared after newline', panel.current_run(first).partial, '')
check('retained text partial/CRLF', panel.log_text(first), 'Hello\nworld\nnext')

-- Batched scheduled renders: many chunks coalesce into one render ------------
local batch = panel.start_run('Batch')
flush()
local before_render = panel._state().render_count
for i = 1, 100 do
  panel.append(batch, 'chunk ' .. i .. '\n')
end
check('append defers rendering until scheduled', panel._state().render_count, before_render)
check('append leaves buffer unchanged before flush', buffer_lines(buf)[1], '')
flush()
check('100 chunks coalesce into one render', panel._state().render_count, before_render + 1)
check('batched output flushed to buffer', buffer_lines(buf)[100], 'chunk 100')

-- Follow tail, manual scroll disables follow, G resumes ------------------------
local follow_id = panel.start_run('Follow')
local follow_lines = {}
for i = 1, 40 do
  follow_lines[i] = 'line ' .. i
end
panel.append(follow_id, table.concat(follow_lines, '\n') .. '\n')
flush()
lines = buffer_lines(buf)
contains('winbar stays pinned with new run name', rendered_winbar(win), 'Follow - running')
check('buffer contains only logs', #lines, 40)
check('follow places cursor on tail', vim.api.nvim_win_get_cursor(win)[1], #lines)
check('tail visible while following', vim.fn.line('w$', win), #lines)
check('follow is active', panel.is_following(), true)
panel.scroll(-5)
check('scrolling up disables follow', panel.is_following(), false)
local scrolled_line = vim.api.nvim_win_get_cursor(win)[1]
local scrolled_text = buffer_lines(buf)[scrolled_line]
panel.append(follow_id, 'line 41\n')
flush()
lines = buffer_lines(buf)
check('scrolled cursor stays on same line number', vim.api.nvim_win_get_cursor(win)[1], scrolled_line)
check('scrolled content does not move', buffer_lines(buf)[scrolled_line], scrolled_text)
check('scrolled viewport does not jump to tail', vim.fn.line('w$', win) < #lines, true)
focus_original()
vim.api.nvim_set_current_win(win)
press(buf, 'G')
check('G resumes follow', panel.is_following(), true)
check('G shows latest line', vim.api.nvim_win_get_cursor(win)[1], #lines)
vim.api.nvim_feedkeys('k', 'x', false)
check('plain cursor movement disables follow', panel.is_following(), false)
check('plain cursor movement moved up', vim.api.nvim_win_get_cursor(win)[1], #lines - 1)
press(buf, 'G')
check('G after plain movement resumes follow', panel.is_following(), true)
press(buf, 'gg')
check('gg disables follow', panel.is_following(), false)
check('gg goes to top', vim.api.nvim_win_get_cursor(win)[1], 1)
panel.append(follow_id, 'line 42\n')
flush()
check('top view stays put without follow', vim.api.nvim_win_get_cursor(win)[1], 1)
focus_original()
panel.follow()
check('follow API jumps to tail', vim.api.nvim_win_get_cursor(win)[1], vim.api.nvim_buf_line_count(buf))

-- Minimize is one clickable status row (winbar only), restore keeps view ------
panel.scroll(-4)
local saved_before_min = vim.api.nvim_win_get_cursor(win)[1]
vim.o.winheight = 2
vim.o.winminheight = 2
focus_original()
click_winbar(1, 'l')
check('minimize marks state', panel.is_minimized(), true)
check('minimized height is one status row', vim.api.nvim_win_get_height(win), 1)
info = vim.fn.getwininfo(win)[1]
check('minimized hides text rows', info.height, 0)
check('minimized keeps clickable winbar row', info.winbar, 1)
check('minimize preserves focus', vim.api.nvim_get_current_win(), orig_win)
contains('minimized winbar shows restore control', rendered_winbar(win), '[+]')
contains('minimized winbar shows close control', rendered_winbar(win), '[x]')
contains('minimized winbar shows stop control', rendered_winbar(win), '[■ Stop]')
contains('minimized winbar keeps run name', rendered_winbar(win), 'Follow')
check('winminheight user value preserved while minimized', vim.o.winminheight, 2)
click_winbar(1, 'l')
check('restore marks state', panel.is_minimized(), false)
check('restored height', vim.api.nvim_win_get_height(win), 10)
info = vim.fn.getwininfo(win)[1]
check('restored text height', info.height, 9)
check('restore preserves focus', vim.api.nvim_get_current_win(), orig_win)
check('winminheight unchanged after restore', vim.o.winminheight, 2)
check('scroll position restored after minimize', vim.api.nvim_win_get_cursor(win)[1], saved_before_min)
check('restored buffer shows logs', #buffer_lines(buf) > 1, true)

click_winbar(1, 'l')
vim.o.winminheight = 1
click_winbar(1, 'l')
check('restore does not overwrite user winminheight change', vim.o.winminheight, 1)
vim.o.winminheight = 2

focus_original()
vim.api.nvim_set_current_win(win)
press(buf, 'm')
check('m minimizes', panel.is_minimized(), true)
check('m leaves one status row', vim.api.nvim_win_get_height(win), 1)
press(buf, '<CR>')
check('Enter restores', panel.is_minimized(), false)
check('Enter restores height', vim.api.nvim_win_get_height(win), 10)
focus_original()
check('non-left winbar click ignored', (function()
  local height_before = vim.api.nvim_win_get_height(win)
  click_winbar(1, 'r')
  return vim.api.nvim_win_get_height(win) == height_before and not panel.is_minimized()
end)(), true)

-- Click and panel Shift+F5 route through the shared selected-run stop action ---
local orig_commands = package.loaded['netbeans_lsp.commands']
local stop_calls = 0
package.loaded['netbeans_lsp.commands'] = {
  run_stop = function()
    stop_calls = stop_calls + 1
    return 1
  end,
}
local stop_log_before = panel.log_text(follow_id)
focus_original()
click_winbar(3, 'l')
check('stop click calls shared stop action', stop_calls, 1)
check('stop click preserves focus', vim.api.nvim_get_current_win(), orig_win)
check('stop click keeps panel open', panel.is_open(), true)
check('stop click keeps expanded state', panel.is_minimized(), false)
check('stop click retains log text', panel.log_text(follow_id), stop_log_before)
click_winbar(3, 'r')
check('non-left stop click ignored', stop_calls, 1)
click_winbar(1, 'l')
check('minimized before stop click', panel.is_minimized(), true)
click_winbar(3, 'l')
check('stop click from minimized calls shared stop action', stop_calls, 2)
check('stop click from minimized preserves focus', vim.api.nvim_get_current_win(), orig_win)
check('stop click from minimized stays minimized', panel.is_minimized(), true)
check('stop click from minimized keeps one status row', vim.api.nvim_win_get_height(win), 1)
contains('minimized winbar keeps stop control after stop click', rendered_winbar(win), '[■ Stop]')
focus_original()
vim.api.nvim_set_current_win(win)
press(buf, '<S-F5>')
check('panel Shift+F5 calls shared stop action', stop_calls, 3)
check('panel Shift+F5 keeps minimized state', panel.is_minimized(), true)
check('panel Shift+F5 keeps panel open', panel.is_open(), true)
press(buf, '<CR>')
check('restore after minimized stop', panel.is_minimized(), false)
check('restored winbar keeps stop control', (function()
  return rendered_winbar(win):find('[■ Stop]', 1, true) ~= nil
end)(), true)
focus_original()
vim.api.nvim_set_current_win(win)
press(buf, '<S-F5>')
check('expanded panel Shift+F5 calls shared stop action', stop_calls, 4)
check('expanded panel Shift+F5 keeps panel open', panel.is_open(), true)
check('expanded panel Shift+F5 keeps expanded state', panel.is_minimized(), false)
check('expanded panel Shift+F5 retains log text', panel.log_text(follow_id), stop_log_before)
focus_original()
package.loaded['netbeans_lsp.commands'] = orig_commands

-- Long names truncate before the run name, preserving all controls ------------
local long_name = 'org.springframework.samples.petclinic.PetClinicApplication'
local long_status = 'stop unconfirmed'
local long_id = panel.start_run(long_name)
panel.set_status(long_id, long_status)
flush()
contains('winbar marks truncation immediately before long run name', vim.wo[win].winbar, '  %<' .. long_name)
for _, width in ipairs({ 80, 50 }) do
  local text = rendered_winbar_at_width(win, width)
  check('long name expanded width ' .. width .. ' respects width', vim.fn.strdisplaywidth(text) <= width, true)
  contains('long name expanded width ' .. width .. ' keeps minimize', text, '[-]')
  contains('long name expanded width ' .. width .. ' keeps close', text, '[x]')
  contains('long name expanded width ' .. width .. ' keeps stop', text, '[■ Stop]')
end
click_winbar(1, 'l')
check('long name minimizes', panel.is_minimized(), true)
check('long name minimized is one status row', vim.api.nvim_win_get_height(win), 1)
for _, width in ipairs({ 80, 50 }) do
  local text = rendered_winbar_at_width(win, width)
  check('long name minimized width ' .. width .. ' respects width', vim.fn.strdisplaywidth(text) <= width, true)
  contains('long name minimized width ' .. width .. ' keeps restore', text, '[+]')
  contains('long name minimized width ' .. width .. ' keeps close', text, '[x]')
  contains('long name minimized width ' .. width .. ' keeps stop', text, '[■ Stop]')
end
click_winbar(1, 'l')
check('long name restores expanded state', panel.is_minimized(), false)

-- Bounded retained lines ------------------------------------------------------
local bounded = panel.start_run('Bounded')
local parts = {}
for i = 1, panel.MAX_LINES + 505 do
  parts[i] = 'bounded ' .. i
end
panel.append(bounded, table.concat(parts, '\n') .. '\n')
flush()
local run = panel.current_run(bounded)
check('retained lines bounded', #run.lines, panel.MAX_LINES)
check('oldest retained line dropped', run.lines[1], 'bounded ' .. 506)
check('newest line retained', run.lines[#run.lines], 'bounded ' .. (panel.MAX_LINES + 505))
lines = buffer_lines(buf)
check('panel buffer bounded', #lines, panel.MAX_LINES)
check('first buffer line is first retained log line', lines[1], 'bounded 506')
check('panel viewport follows newest after trim', vim.api.nvim_win_get_cursor(win)[1], #lines)
panel.append(bounded, string.rep('x', panel.MAX_PARTIAL + 100))
check('partial buffer bounded', #panel.current_run(bounded).partial, panel.MAX_PARTIAL)

-- Unknown run ids do not fall back to the current/latest run -------------------
check('current_run(unknown) is nil', panel.current_run(99999), nil)
check('current_run(id) resolves exact run', panel.current_run(bounded).name, 'Bounded')

-- Manual close by click does not stop/clear; output continues; reopen restores --
local manual = panel.start_run('Manual close')
panel.append(manual, 'first\n')
flush()
check('unknown older id does not resolve current', panel.current_run(123456), nil)
panel.open(manual)
focus_original()
click_winbar(2, 'l')
check('click close removes window', vim.api.nvim_win_is_valid(win), false)
check('click close marks panel closed', panel.is_open(), false)
check('click close preserves focus', vim.api.nvim_get_current_win(), orig_win)
check('closed run still active', panel.current_run(manual).active, true)
panel.append(manual, 'second while closed\n')
flush()
check('output while closed does not reopen', panel.is_open(), false)
check('retained output grows while closed', panel.log_text(manual), 'first\nsecond while closed')
panel.finish(manual, 0)
flush()
check('finished status retained while closed', panel.current_run(manual).status, 'exit 0')
local reopened_win, reopened_buf = panel.open()
check_true('reopen creates split', reopened_win ~= nil and vim.api.nvim_win_is_valid(reopened_win))
check('reopen preserves focus', vim.api.nvim_get_current_win(), orig_win)
check('reopen keeps 10-line height', vim.api.nvim_win_get_height(reopened_win), 10)
local reopened_text = table.concat(buffer_lines(reopened_buf), '\n')
contains('reopen retains old output', reopened_text, 'first')
contains('reopen retains output after close', reopened_text, 'second while closed')
contains('reopen shows finished status in winbar', rendered_winbar(reopened_win), 'Manual close - exit 0')
win, buf = reopened_win, reopened_buf

-- Close minimized panel restores winminheight and reopens expanded -------------
local qrun = panel.start_run('Q close')
panel.append(qrun, 'still alive\n')
flush()
focus_original()
click_winbar(1, 'l')
check('minimized before close', panel.is_minimized(), true)
check('winminheight unchanged while minimized before close', vim.o.winminheight, 2)
click_winbar(2, 'l')
check('click close while minimized works', panel.is_open(), false)
check('close while minimized leaves winminheight unchanged', vim.o.winminheight, 2)
panel.open(qrun)
check('reopen after minimized close is expanded', vim.api.nvim_win_get_height(panel._state().win), 10)
win, buf = panel._state().win, panel._state().buf
focus_original()
vim.api.nvim_set_current_win(win)
press(buf, 'q')
check('q closes panel', panel.is_open(), false)
check('q does not stop run', panel.current_run(qrun).active, true)
check('q returns focus away from closed panel', vim.api.nvim_win_is_valid(win), false)
panel.finish(qrun, 'done')
flush()
focus_original()

-- Externally closing a minimized owned window cleans state and leaks nothing --
local ext_run = panel.start_run('External close')
panel.append(ext_run, 'external output\n')
local ext_win = panel.open(ext_run)
flush()
focus_original()
click_winbar(1, 'l')
check('external close case minimized', panel.is_minimized(), true)
check('external close case winminheight preserved', vim.o.winminheight, 2)
vim.api.nvim_win_close(ext_win, true)
vim.wait(500, function()
  return panel._state().win == nil and panel._state().buf == nil
end, 5)
check('external close clears open state', panel.is_open(), false)
check('external close clears minimized state', panel.is_minimized(), false)
check('external close clears saved window', panel._state().win, nil)
check('external close clears saved buffer', panel._state().buf, nil)
check('external close does not leak winminheight', vim.o.winminheight, 2)
check('external close does not stop run', panel.current_run(ext_run).active, true)
check('external close preserves focus', vim.api.nvim_get_current_win(), orig_win)
local ext_reopen = panel.open(ext_run)
check_true('reopen after external close works', ext_reopen ~= nil and vim.api.nvim_win_is_valid(ext_reopen))
check('reopen after external close is expanded', vim.api.nvim_win_get_height(ext_reopen), 10)
check('reopen after external close shows logs', buffer_lines(panel._state().buf)[1], 'external output')
contains('reopen after external close shows winbar controls', rendered_winbar(ext_reopen), '[-]')
panel.close()
focus_original()

-- Externally wiping the owned buffer also cleans state/close if needed --------
local wipe_run = panel.start_run('External wipe')
panel.append(wipe_run, 'wiped output\n')
local wipe_win, wipe_buf = panel.open(wipe_run)
flush()
focus_original()
vim.api.nvim_buf_delete(wipe_buf, { force = true })
vim.wait(500, function()
  return panel._state().win == nil and panel._state().buf == nil
end, 5)
check('external wipe clears open state', panel.is_open(), false)
check('external wipe closes or detaches owned window', not vim.api.nvim_win_is_valid(wipe_win) or vim.api.nvim_win_get_buf(wipe_win) ~= wipe_buf, true)
check('external wipe leaves winminheight unchanged', vim.o.winminheight, 2)
check('external wipe does not stop run', panel.current_run(wipe_run).active, true)
local wipe_reopen = panel.open(wipe_run)
check_true('reopen after external wipe works', wipe_reopen ~= nil and vim.api.nvim_win_is_valid(wipe_reopen))
check('reopen after external wipe is expanded', vim.api.nvim_win_get_height(wipe_reopen), 10)
check('reopen after external wipe shows logs', buffer_lines(panel._state().buf)[1], 'wiped output')
panel.close()
focus_original()

-- Multiple launches stay isolated ----------------------------------------------
local old_run = panel.start_run('Old launch')
panel.append(old_run, 'old partial')
panel.open(old_run)
flush()
focus_original()
local new_run = panel.start_run('New launch')
panel.append(new_run, 'new output\n')
flush()
local new_lines = buffer_lines(panel._state().buf)
contains('new launch selected in winbar', rendered_winbar(panel._state().win), 'New launch')
check('new launch does not show old output', #new_lines, 1)
check('new launch buffer is new line', new_lines[1], 'new output')
panel.append(old_run, ' late old\n')
flush()
check('late old output does not change new view', table.concat(buffer_lines(panel._state().buf), '\n'), 'new output')
contains('old run retained its late output', panel.log_text(old_run), 'old partial late old')
panel.finish(old_run, 1)
flush()
contains('old finish does not change new winbar', rendered_winbar(panel._state().win), 'New launch - running')
check('set_status on finished run ignored', panel.set_status(old_run, 'compiling'), false)
flush()
contains('old status does not change new winbar', rendered_winbar(panel._state().win), 'New launch - running')
panel.finish(new_run, 0)
flush()
contains('new finish updates winbar', rendered_winbar(panel._state().win), 'New launch - exit 0')
check('old run status retained', panel.current_run(old_run).status, 'exit 1')
check('old output is scoped to its run', panel.log_text(old_run), 'old partial late old')
check('new output is scoped to its run', panel.log_text(new_run), 'new output')
panel.open(old_run)
contains('can display an older retained run', rendered_winbar(panel._state().win), 'Old launch - exit 1')
check('old run body shown', buffer_lines(panel._state().buf)[1], 'old partial late old')

-- Retained run count bounded and evicted ids ignored ---------------------------
panel.open(new_run)
local first_evicted
for i = 1, panel.MAX_RUNS + 3 do
  local id = panel.start_run('Retained ' .. i)
  if i == 1 then
    first_evicted = id
  end
  panel.append(id, 'retained output ' .. i .. '\n')
  flush()
  panel.finish(id, 0)
end
flush()
local st = panel._state()
check('retained run count bounded', #st.runs, panel.MAX_RUNS)
check('oldest finished run evicted', st.by_id[first_evicted], nil)
check('evicted id log empty', panel.log_text(first_evicted), '')
panel.append(first_evicted, 'ignored late output\n')
check('append to evicted id ignored', panel.log_text(first_evicted), '')

local final_buf = panel._state().buf
local final_stop_map = vim.api.nvim_buf_call(final_buf, function()
  return vim.fn.maparg('<S-F5>', 'n', false, true).callback
end)
check('panel buffer exposes Shift+F5 stop mapping', type(final_stop_map), 'function')
panel.close()
check('panel close wipes owned buffer and stop mapping', vim.api.nvim_buf_is_valid(final_buf), false)
vim.o.winminheight = 1
vim.o.winheight = 1

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
