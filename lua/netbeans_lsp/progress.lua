--- Import, indexing, and message feedback for the NetBeans language server.
---
--- NetBeans reports import/indexing through standard `$/progress` work-done
--- reports (rendered in place in the message area), `window/showMessage` (the
--- final "Indexing completed." and setup warnings), and NetBeans-specific
--- `output/*` server requests that stream Maven/Gradle console output. The
--- streams are captured to the session's log directory; failures are surfaced
--- with the actionable lines and the log path.

local state = require('netbeans_lsp.state')

local M = {}

local TITLE = 'NetBeans LSP'

local by_client = {}
local enabled = true
local echo = true
local finish_line

local function now_ms()
  return vim.uv and vim.uv.now() or vim.fn.reltimefloat(vim.fn.reltime()) * 1000
end

--- @param client_id integer
--- @return table
local function get_state(client_id)
  local st = by_client[client_id]
  if not st then
    st = {
      tokens = {},
      outputs = {},
      output_order = {},
      messages = {},
      seen_messages = {},
      log_messages = {},
      log_buffers = {},
      failed_outputs = {},
      pending_failure_timers = {},
    }
    by_client[client_id] = st
  end
  return st
end

--- @param client_id integer
--- @return table|nil
function M.client_state(client_id)
  return by_client[client_id]
end

--- @param client vim.lsp.Client
function M.attach(client)
  local st = get_state(client.id)
  st.session = state.for_client(client.id) or state.attach_client(client)
  st.attached_at = now_ms()
end

--- @param client_id integer
function M.detach(client_id)
  local st = by_client[client_id]
  if st then
    for _, timer in pairs(st.pending_failure_timers) do
      pcall(function()
        timer:stop()
        if not timer:is_closing() then
          timer:close()
        end
      end)
    end
    if vim.in_fast_event() then
      -- on_exit runs in a fast event, where nvim_echo is not allowed.
      vim.schedule(function()
        finish_line(st, nil, true)
      end)
    else
      finish_line(st, nil, true)
    end
    M.flush_logs(client_id)
  end
  by_client[client_id] = nil
end

--- @param client_id integer
function M.flush_logs(client_id)
  local st = by_client[client_id]
  if not st then
    return
  end
  for path, text in pairs(st.log_buffers) do
    if text ~= '' then
      local fd = io.open(path, 'a')
      if fd then
        fd:write(text)
        fd:close()
      end
      st.log_buffers[path] = ''
    end
  end
end

--- @param st table
--- @param path string
--- @param text string
local function append_log(st, path, text)
  local pending = (st.log_buffers[path] or '') .. text
  st.log_buffers[path] = pending
  if #pending >= 4096 then
    local fd = io.open(path, 'a')
    if fd then
      fd:write(pending)
      fd:close()
    end
    st.log_buffers[path] = ''
  end
end

--- Pure text wrapper: keep every line within `width` display cells.
--- @param text string
--- @param width integer|nil
--- @return string
function M.wrap(text, width)
  text = tostring(text or ''):gsub('\r\n', '\n'):gsub('\r', '\n')
  width = width or math.max(40, math.min(100, (vim.o.columns or 80) - 16))

  local function cut_cells(value, cells)
    local out, used = {}, 0
    for _, ch in ipairs(vim.fn.split(value, [[\zs]])) do
      local w = vim.fn.strdisplaywidth(ch, used)
      if used + w > cells then
        break
      end
      out[#out + 1] = ch
      used = used + w
    end
    return table.concat(out)
  end

  local lines = {}
  for raw in (text .. '\n'):gmatch('(.-)\n') do
    if vim.fn.strdisplaywidth(raw) <= width then
      lines[#lines + 1] = raw
    else
      local current = ''
      for word in raw:gmatch('%S+') do
        local candidate = current == '' and word or (current .. ' ' .. word)
        if vim.fn.strdisplaywidth(candidate) <= width then
          current = candidate
        else
          if current ~= '' then
            lines[#lines + 1] = current
            current = ''
          end
          if vim.fn.strdisplaywidth(word) > width then
            local rest = word
            while vim.fn.strdisplaywidth(rest) > width do
              local part = cut_cells(rest, width)
              if part == '' then
                break
              end
              lines[#lines + 1] = part
              rest = rest:sub(#part + 1)
            end
            current = rest
          else
            current = word
          end
        end
      end
      lines[#lines + 1] = current
    end
  end
  return table.concat(lines, '\n')
end

--- @param level integer
--- @param text string
local function notify(level, text)
  vim.notify(TITLE .. ': ' .. M.wrap(text), level)
end

--- @param level integer|nil
--- @return integer
local function lsp_level_to_vim(level)
  if level == 1 then
    return vim.log.levels.ERROR
  elseif level == 2 then
    return vim.log.levels.WARN
  elseif level == 4 then
    return vim.log.levels.DEBUG
  end
  return vim.log.levels.INFO
end

--- Detect build failures in one line of Maven/Gradle output.
--- @param line string
--- @return boolean
function M.is_failure_line(line)
  return line:find('BUILD FAILURE', 1, true) ~= nil
    or line:find('BUILD FAILED', 1, true) ~= nil
    or line:find('FAILURE: Build failed', 1, true) ~= nil
    or line:find('FAILURE: Build completed with failures', 1, true) ~= nil
    or line:find('%sFAILURE%s%[') ~= nil
    or line:find('^%[ERROR%]') ~= nil
    or line:find('> Task .- FAILED') ~= nil
    or line:find('Failed to execute goal', 1, true) ~= nil
    or line:find('Could not resolve dependencies', 1, true) ~= nil
    or line:find('Could not find artifact', 1, true) ~= nil
    or line:find('Compilation failed', 1, true) ~= nil
    or line:find('cannot find symbol', 1, true) ~= nil
    or line:find('error:', 1, true) ~= nil
end

--- Lines worth showing in an import-failure summary, as opposed to Maven/Gradle
--- timing and separator noise.
--- @param line string
--- @return boolean
function M.is_important_failure_line(line)
  if not line:find('%S') then
    return false
  end
  if line:match('^%-+$') or line:find('Total time:', 1, true) or line:find('Finished at:', 1, true) then
    return false
  end
  return line:find('^%[ERROR%]') ~= nil
    or line:find('FAILURE', 1, true) ~= nil
    or line:find('Failed to execute goal', 1, true) ~= nil
    or line:find('Could not ', 1, true) ~= nil
    or line:find('cannot find symbol', 1, true) ~= nil
    or line:find('error:', 1, true) ~= nil
    or line:find('dependency:', 1, true) ~= nil
    or line:find('The POM for', 1, true) ~= nil
    or line:find('Compilation failure', 1, true) ~= nil
    or line:find('-> %[Help', 1, true) ~= nil
end

--- @param line string
--- @return boolean
function M.is_success_line(line)
  return line:find('BUILD SUCCESSFUL', 1, true) ~= nil
    or line:find('BUILD SUCCESS', 1, true) ~= nil
end

local function rank_for(title)
  if type(title) ~= 'string' then
    return 0
  end
  local lower = title:lower()
  if lower:find('scanning', 1, true) or lower:find('indexing', 1, true) then
    return 3
  end
  if lower:find('priming', 1, true) or lower:find('preparing project', 1, true) then
    return 2
  end
  if lower:find('collecting workspace', 1, true) then
    return 1
  end
  return 0
end

--- @param text string
--- @param width integer
--- @return string
local function fit(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local out, used = {}, 0
  local budget = math.max(1, width - 1)
  for _, ch in ipairs(vim.fn.split(text, [[\zs]])) do
    local w = vim.fn.strdisplaywidth(ch, used)
    if used + w > budget then
      break
    end
    out[#out + 1] = ch
    used = used + w
  end
  return table.concat(out) .. '…'
end

--- @param st table
--- @param text string
--- @param percent integer|nil
--- @param status string|nil
local function paint(st, text, percent, status)
  if not enabled or not echo then
    return
  end
  local budget = (vim.v.echospace or vim.o.columns or 80) - 2
  local shown = fit(text, budget)
  local opts = {
    id = st.msg_id,
    kind = 'progress',
    source = 'netbeans-lsp.nvim',
    title = TITLE,
    status = status or 'running',
  }
  if percent ~= nil and status ~= 'success' then
    opts.percent = percent
  end
  local ok, id = pcall(vim.api.nvim_echo, { { shown } }, false, opts)
  if ok then
    st.msg_id = id
  end
end

--- @param st table
--- @param text string|nil
--- @param clear boolean|nil
finish_line = function(st, text, clear)
  if not st.msg_id then
    return
  end
  if not enabled or not echo then
    st.msg_id = nil
    return
  end
  if clear then
    pcall(vim.api.nvim_echo, { { '' } }, false, {
      id = st.msg_id,
      kind = 'progress',
      source = 'netbeans-lsp.nvim',
      status = 'success',
    })
  elseif text then
    pcall(vim.api.nvim_echo, { { fit(text, (vim.v.echospace or vim.o.columns or 80) - 2) } }, false, {
      id = st.msg_id,
      kind = 'progress',
      source = 'netbeans-lsp.nvim',
      title = TITLE,
      status = 'success',
    })
  end
  st.msg_id = nil
end

local install_msg_id

--- Show an in-place progress line for download/installation work that is not
--- tied to an LSP client.
--- @param text string
--- @param percent integer|number|nil
function M.install_progress(text, percent)
  if not enabled or not echo then
    return
  end
  local budget = (vim.v.echospace or vim.o.columns or 80) - 2
  local opts = {
    id = install_msg_id,
    kind = 'progress',
    source = 'netbeans-lsp.nvim',
    title = TITLE,
    status = 'running',
  }
  if percent ~= nil then
    opts.percent = math.max(0, math.min(100, math.floor(percent)))
  end
  local ok, id = pcall(vim.api.nvim_echo, { { fit(text, budget) } }, false, opts)
  if ok then
    install_msg_id = id
  end
end

--- Close the installation progress line and optionally notify a summary.
--- @param text string|nil
--- @param level integer|nil
function M.finish_install_progress(text, level)
  if install_msg_id and enabled and echo then
    pcall(vim.api.nvim_echo, { { '' } }, false, {
      id = install_msg_id,
      kind = 'progress',
      source = 'netbeans-lsp.nvim',
      status = 'success',
    })
  end
  install_msg_id = nil
  if text and text ~= '' then
    notify(level or vim.log.levels.INFO, text)
  end
end

--- @param t table
--- @return string, integer|nil
local function describe(t)
  local title = t.title or ''
  local message = t.message
  if type(message) == 'string' and (message == '' or message == title) then
    message = nil
  end
  if type(message) == 'string' and message:match('^%s*%d+%s*%%%s*$') then
    message = nil
  end
  local text = message and (title .. ': ' .. message) or title
  return text, t.percent
end

--- @param st table
local function repaint_from_tokens(st)
  local best, best_rank = nil, -1
  for _, token in pairs(st.tokens) do
    local rank = rank_for(token.title)
    if rank > best_rank then
      best, best_rank = token, rank
    end
  end
  if not best then
    return
  end
  st.phase = { title = best.title, message = best.message, percent = best.percent }
  local text, percent = describe(best)
  if st.indexed then
    return
  end
  paint(st, text, percent, 'running')
end

--- Fold one `$/progress` notification into the client state.
--- @param client_id integer
--- @param params table `{ token, value }`
function M.on_progress(client_id, params)
  local value = params and params.value
  if type(value) ~= 'table' then
    return
  end
  local token = params.token
  if token == nil then
    return
  end
  local st = get_state(client_id)
  st.started = true
  if value.kind == 'end' then
    st.tokens[token] = nil
    if next(st.tokens) == nil then
      -- Keep the last phase on screen until indexing completes; a short gap
      -- between priming and scanning is normal.
      return
    end
  else
    local t = st.tokens[token] or {}
    st.tokens[token] = t
    if value.title then
      t.title = value.title
    end
    if value.message ~= nil then
      t.message = value.message
    end
    if type(value.percentage) == 'number' then
      t.percent = value.percentage
    end
  end
  repaint_from_tokens(st)
end

--- @param client_id integer
--- @param message string|nil
--- @return boolean true if this call completed indexing
function M.mark_indexed(client_id, message)
  local st = get_state(client_id)
  if st.indexed then
    return false
  end
  st.indexed = true
  st.indexing_done_at = now_ms()
  st.last_status = message or 'Indexing completed.'
  st.tokens = {}
  finish_line(st, 'Indexing completed')
  notify(vim.log.levels.INFO, 'Indexing completed.')
  local session = st.session or state.for_client(client_id)
  if session and type(session.on_indexed) == 'function' then
    pcall(session.on_indexed, client_id, st.last_status)
  end
  return true
end

--- @param st table
--- @param name string
--- @return table
local function output_state(st, name)
  local out = st.outputs[name]
  if not out then
    out = {
      name = name,
      lines = {},
      partial = '',
      errors = {},
      failure_detected = false,
      success_detected = false,
      started_at = now_ms(),
    }
    st.outputs[name] = out
    st.output_order[#st.output_order + 1] = name
  end
  return out
end

--- @param out table
--- @param line string
local function observe_output_line(st, out, line)
  out.lines[#out.lines + 1] = line
  if #out.lines > 4000 then
    table.remove(out.lines, 1)
  end
  if M.is_failure_line(line) then
    out.failure_detected = true
    if M.is_important_failure_line(line) and #out.errors < 20 then
      out.errors[#out.errors + 1] = vim.trim(line)
    end
  elseif out.failure_detected and #out.errors < 20 and M.is_important_failure_line(line) then
    out.errors[#out.errors + 1] = vim.trim(line)
  end
  if M.is_success_line(line) then
    out.success_detected = true
  end
end

--- @param client_id integer
--- @param st table
--- @param out table
local function schedule_failure_report(client_id, st, out)
  if st.failed_outputs[out.name] then
    return
  end
  st.failed_outputs[out.name] = true
  local timer = (vim.uv or vim.loop).new_timer()
  if not timer then
    return
  end
  st.pending_failure_timers[out.name] = timer
  timer:start(350, 0, function()
    vim.schedule(function()
      local current = by_client[client_id]
      if current ~= st then
        return
      end
      current.pending_failure_timers[out.name] = nil
      if not timer:is_closing() then
        timer:close()
      end
      M.flush_logs(client_id)
      local details = {}
      for _, line in ipairs(out.errors) do
        if line ~= '' then
          details[#details + 1] = line
          if #details >= 5 then
            break
          end
        end
      end
      if #details == 0 then
        details = { 'Build output reported a failure.' }
      end
      if out.name == 'Priming app' or (out.name or ''):lower():find('priming') then
        details = vim.list_extend({
          'Priming the Maven project failed. Check the dependency, plugin, or proxy settings in the POM.',
        }, details)
      end
      local session = current.session or state.for_client(client_id)
      local log_path = session and session.output_log or vim.fs.joinpath(state.base(), 'sessions')
      local text = table.concat({
        (out.name or 'Import') .. ' failed:',
        table.concat(details, '\n'),
        'Full output: ' .. log_path,
        'Run :checkhealth netbeans-lsp.nvim for setup details.',
      }, '\n')
      st.failures = st.failures or {}
      st.failures[#st.failures + 1] = { name = out.name, lines = details, log = log_path, at = now_ms() }
      notify(vim.log.levels.ERROR, text)
    end)
  end)
end

--- @param st table
--- @param name string
local function reset_output(st, name)
  local out = output_state(st, name)
  out.lines = {}
  out.partial = ''
  out.errors = {}
  out.failure_detected = false
  out.success_detected = false
  out.started_at = now_ms()
  st.failed_outputs[name] = nil
end

--- @param client_id integer
--- @param st table
--- @param message table
local function handle_output_write(client_id, st, message)
  local name = message.outputName or 'Build output'
  local out = output_state(st, name)
  local text = tostring(message.message or '')
  local session = st.session or state.for_client(client_id)
  if session then
    append_log(st, session.output_log, text)
  end
  local combined = out.partial .. text
  local start = 1
  while true do
    local nl = combined:find('\n', start, true)
    if not nl then
      break
    end
    local line = combined:sub(start, nl - 1)
    observe_output_line(st, out, line)
    start = nl + 1
  end
  out.partial = combined:sub(start)
  if not message.stdIO and text ~= '' then
    -- Some NetBeans requests write a whole chunk without newlines; keep it visible/recorded.
    if out.partial ~= '' and #out.partial > 600 then
      observe_output_line(st, out, out.partial)
      out.partial = ''
    end
  end
  -- Schedule only after any long non-stdio fragment has been observed, since
  -- that fragment may be the one carrying the failure marker.
  if out.failure_detected then
    schedule_failure_report(client_id, st, out)
  end
end

--- @param client_id integer
--- @param st table
--- @param message table
local function handle_show_message(client_id, st, message)
  local text = type(message) == 'table' and message.message or tostring(message)
  local level = lsp_level_to_vim(type(message) == 'table' and message.type or nil)
  st.last_message = text
  if type(text) == 'string' and text:find('Indexing completed', 1, true) then
    if not st.indexed then
      st.seen_messages[text] = true
      M.mark_indexed(client_id, text)
    end
    return
  end
  if st.seen_messages[text] then
    return
  end
  st.seen_messages[text] = true
  st.messages[#st.messages + 1] = { level = type(message) == 'table' and message.type or 3, message = text, at = now_ms() }
  if #st.messages > 30 then
    table.remove(st.messages, 1)
  end
  notify(level, text)
end

--- @param client_id integer
--- @param st table
--- @param params table
function M._handle_show_message_request(client_id, st, params)
  local text = tostring(params.message or '')
  st.last_request = text
  if not st.seen_messages[text] then
    st.seen_messages[text] = true
    st.messages[#st.messages + 1] = { level = params.type or 2, message = text, at = now_ms() }
    if #st.messages > 30 then
      table.remove(st.messages, 1)
    end
    notify(lsp_level_to_vim(params.type), text)
  end

  local actions = params.actions or {}
  if #actions == 0 then
    return vim.NIL
  end
  if #vim.api.nvim_list_uis() == 0 then
    -- Headless sessions cannot answer a picker; do not answer on the user's behalf.
    return vim.NIL
  end
  local co, is_main = coroutine.running()
  if co and not is_main then
    local opts = {
      prompt = 'NetBeans LSP: choose an action: ',
      format_item = function(action)
        return action.title or ''
      end,
    }
    vim.ui.select(actions, opts, function(choice)
      vim.schedule(function()
        coroutine.resume(co, choice or vim.NIL)
      end)
    end)
    return coroutine.yield()
  end
  -- Fallback for a non-coroutine handler: do not block the UI thread.
  return vim.NIL
end

--- Handlers for the custom notifications/requests NetBeans uses.
--- @return table<string, function>
function M.handlers()
  return {
    ['window/showStatusBarMessage'] = function(_, params, ctx)
      local st = get_state(ctx.client_id)
      local text = type(params) == 'table' and params.message or tostring(params)
      st.last_status = text
      if type(text) == 'string' and text:find('Indexing completed', 1, true) then
        M.mark_indexed(ctx.client_id, text)
      elseif type(params) == 'table' and (params.type == 1 or params.type == 2) and not st.seen_messages[text] then
        st.seen_messages[text] = true
        notify(lsp_level_to_vim(params.type), text)
      end
    end,
    ['window/showMessage'] = function(_, params, ctx)
      handle_show_message(ctx.client_id, get_state(ctx.client_id), params)
    end,
    ['window/showMessageRequest'] = function(_, params, ctx)
      return M._handle_show_message_request(ctx.client_id, get_state(ctx.client_id), params)
    end,
    ['window/logMessage'] = function(_, params, ctx)
      local st = get_state(ctx.client_id)
      local entry = {
        level = type(params) == 'table' and params.type or 4,
        message = type(params) == 'table' and params.message or tostring(params),
        at = now_ms(),
      }
      st.log_messages[#st.log_messages + 1] = entry
      if #st.log_messages > 30 then
        table.remove(st.log_messages, 1)
      end
      if entry.level == 1 and not st.seen_messages[entry.message] then
        -- Errors can carry actionable setup details; surface them once.
        st.seen_messages[entry.message] = true
        notify(vim.log.levels.ERROR, tostring(entry.message))
      end
      if type(entry.message) == 'string' and entry.message:find('Project runtime JDK set to', 1, true) then
        st.project_jdk = vim.trim(entry.message:gsub('^.*Project runtime JDK set to%s*', ''))
      elseif type(entry.message) == 'string' and entry.message:find('Project runtime JDK unset', 1, true) then
        st.project_jdk = nil
      end
    end,
    ['output/reset'] = function(_, params, ctx)
      local st = get_state(ctx.client_id)
      local name = type(params) == 'string' and params or 'Build output'
      reset_output(st, name)
      local session = st.session or state.for_client(ctx.client_id)
      if session then
        append_log(st, session.output_log, '\n--- ' .. name .. ' ---\n')
      end
      return vim.NIL
    end,
    ['output/show'] = function(_, params, ctx)
      local st = get_state(ctx.client_id)
      local name = type(params) == 'string' and params or 'Build output'
      output_state(st, name)
      return vim.NIL
    end,
    ['output/close'] = function(_, params, ctx)
      local st = get_state(ctx.client_id)
      local name = type(params) == 'string' and params or 'Build output'
      local out = output_state(st, name)
      if out.partial ~= '' then
        observe_output_line(st, out, out.partial)
        out.partial = ''
      end
      if out.failure_detected then
        schedule_failure_report(ctx.client_id, st, out)
      end
      M.flush_logs(ctx.client_id)
      return vim.NIL
    end,
    ['output/write'] = function(_, params, ctx)
      if type(params) ~= 'table' then
        return vim.NIL
      end
      local st = get_state(ctx.client_id)
      handle_output_write(ctx.client_id, st, params)
      return vim.NIL
    end,
  }
end

--- Install the `LspProgress` autocmd and set the display switches.
--- @param opts { progress: boolean|nil, echo: boolean|nil }
function M.setup(opts)
  opts = opts or {}
  enabled = opts.progress ~= false
  echo = opts.echo ~= false
  local group = vim.api.nvim_create_augroup('NetBeansLspProgress', { clear = true })
  vim.api.nvim_create_autocmd('LspProgress', {
    group = group,
    callback = function(ev)
      local data = ev.data
      if not data or not data.params then
        return
      end
      local client = vim.lsp.get_client_by_id(data.client_id)
      if not client or client.name ~= 'netbeans' then
        return
      end
      M.on_progress(data.client_id, data.params)
    end,
  })
end

--- Stop the autocmd and close any open progress line.
function M.teardown()
  pcall(vim.api.nvim_del_augroup_by_name, 'NetBeansLspProgress')
  for client_id, st in pairs(by_client) do
    finish_line(st, nil, true)
    by_client[client_id] = nil
  end
end

--- @return boolean
function M.is_enabled()
  return enabled
end

return M
