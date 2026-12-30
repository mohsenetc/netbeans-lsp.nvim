--- Interactive refactoring prompts (Milestone 5).
---
--- NetBeans drives multi-step refactorings with server-to-client requests
--- `window/showQuickPick` and `window/showInputBox` while a
--- workspace/executeCommand is in flight, then applies the result with
--- workspace/applyEdit (handled by Neovim natively). Verified live for
--- Extract Superclass on NetBeans 32.0.1: code action
--- `nbls.java.refactor.extract.superclass` prompts for members
--- (quick pick), then for the new class name (input box), then sends an
--- applyEdit creating the superclass file and editing the source.
---
--- Handlers are synchronous (LSP server-request handlers must return a
--- result), so prompts use blocking input with numbered choices. They
--- are plugin defaults: user handlers via native config or
--- opts.lsp.handlers still override them. Refactorings that use HTML
--- pages (Move, Change Method Parameters) need showHtmlPage and are not
--- supported yet.

local M = {}

local function notify(text, level)
  vim.notify('NetBeans LSP: ' .. text, level or vim.log.levels.INFO)
end

--- Blocking text prompt. Indirected so tests/headless scenarios can stub
--- it. Returns the entered string, or '' when cancelled/empty.
--- @param prompt string
--- @param default string|nil
--- @return string
function M._prompt(prompt, default)
  return vim.fn.input({ prompt = prompt, default = default or '' })
end

--- Parse a numeric pick selection. Empty input is cancellation (Esc):
--- accepting the defaults is represented by input() returning the
--- default text itself on Enter, never by an empty string.
--- @param input string
--- @param count integer
--- @param defaults integer[] (kept for signature compatibility)
--- @return integer[]|nil selected 1-based indices (nil = cancel/invalid)
function M._parse_pick(input, count, defaults)
  local _ = defaults
  local text = vim.trim(input or '')
  if text == '' then
    return nil
  end
  local selected, seen = {}, {}
  for token in text:gmatch('[^,%s]+') do
    local n = tonumber(token)
    if n == nil or n < 1 or n > count or math.floor(n) ~= n then
      return nil
    end
    if not seen[n] then
      seen[n] = true
      selected[#selected + 1] = n
    end
  end
  if #selected == 0 then
    return nil
  end
  return selected
end

local function picked_indices(items)
  local defaults = {}
  for i, item in ipairs(items) do
    if type(item) == 'table' and item.picked == true then
      defaults[#defaults + 1] = i
    end
  end
  return defaults
end

--- window/showQuickPick handler.
--- @param params table {placeHolder, canPickMany, items}
--- @return table|table[]|nil selected item(s) or nil on cancel
function M._show_quick_pick(params)
  local items = type(params) == 'table' and params.items or nil
  if type(items) ~= 'table' or #items == 0 then
    return nil
  end
  local can_many = params.canPickMany == true
  local defaults = picked_indices(items)
  local lines = {}
  local title = params.placeHolder or params.title or 'Select'
  lines[#lines + 1] = title
  for i, item in ipairs(items) do
    local label = type(item) == 'table' and tostring(item.label or '?') or '?'
    local desc = type(item) == 'table' and item.description or nil
    lines[#lines + 1] = ('%d: %s%s'):format(i, label, desc and (' — ' .. desc) or '')
  end
  lines[#lines + 1] = can_many and 'Enter numbers separated by commas:' or 'Enter a number:'
  local default_text = table.concat(defaults, ',')
  local prompt_text = table.concat(lines, '\n') .. '\n'
  local selected = nil
  for attempt = 1, 3 do
    local input = M._prompt(prompt_text, default_text)
    if input == nil or input == '' then
      return nil
    end
    selected = M._parse_pick(input, #items, defaults)
    if selected ~= nil and (can_many or #selected == 1) then
      break
    end
    selected = nil
    prompt_text = prompt_text .. '(invalid selection, try again)\n'
  end
  if selected == nil then
    return nil
  end
  -- NbCodeLanguageClient.showQuickPick returns List<QuickPickItem> even
  -- for single-select (verified against the bundle): always a list.
  local out = {}
  for _, idx in ipairs(selected) do
    out[#out + 1] = items[idx]
  end
  return out
end

--- window/showInputBox handler.
--- @param params table {title, prompt, value, password}
--- @return string|nil
function M._show_input_box(params)
  params = type(params) == 'table' and params or {}
  local prompt = params.prompt or params.title or 'Input'
  local default = params.value or ''
  local value = M._prompt(prompt .. ': ', default)
  if value == nil or value == '' then
    return nil
  end
  return value
end

--- Plugin-default LSP handlers for NetBeans prompt requests.
--- @return table
function M.handlers()
  return {
    ['window/showQuickPick'] = function(_, params)
      return M._show_quick_pick(params)
    end,
    ['window/showInputBox'] = function(_, params)
      return M._show_input_box(params)
    end,
  }
end

local function notify_error(text)
  notify(text, vim.log.levels.ERROR)
end

--- Dispatch an Extract Superclass/Interface refactoring at the cursor.
--- @param opts table|nil { bufnr, client }
--- @param kind string 'superclass'|'interface'
--- @return boolean initiated
local function utf8_char_len(text, i)
  local byte = text:byte(i)
  if byte == nil or byte < 0x80 then
    return 1
  elseif byte < 0xC0 then
    return 1
  elseif byte < 0xE0 then
    return 2
  elseif byte < 0xF0 then
    return 3
  end
  return 4
end

--- Convert a 0-based byte column in `line_text` to an LSP character
--- offset in the given encoding. Offsets inside a character clamp to
--- that character's first unit.
--- @param line_text string
--- @param byte_col integer
--- @param encoding string|nil
--- @return integer
function M._byte_to_character(line_text, byte_col, encoding)
  encoding = encoding or 'utf-16'
  byte_col = math.max(0, math.min(tonumber(byte_col) or 0, #line_text))
  if encoding == 'utf-8' then
    while byte_col > 0 do
      local byte = line_text:byte(byte_col)
      if byte == nil or byte < 0xC0 then
        break
      end
      byte_col = byte_col - 1
    end
    return byte_col
  end
  local units = 0
  local i = 1
  while i <= #line_text do
    local char_start = i - 1
    if byte_col <= char_start then
      return units
    end
    local len = utf8_char_len(line_text, i)
    if byte_col < char_start + len then
      return units
    end
    if encoding == 'utf-32' then
      units = units + 1
    else
      units = units + (len == 4 and 2 or 1)
    end
    i = i + len
  end
  return units
end

--- LSP range (in `encoding` units) covering the character at a byte
--- column: start at the character's first unit, end at the next full
--- character boundary (never splitting a multibyte UTF-8 sequence or a
--- UTF-16 surrogate pair). At end-of-line the range collapses to empty.
--- @param line_text string
--- @param byte_col integer
--- @param encoding string|nil
--- @return integer start_char, integer end_char
function M._range_for_cursor(line_text, byte_col, encoding)
  local start_char = M._byte_to_character(line_text, byte_col, encoding)
  local clamped = math.max(0, math.min(tonumber(byte_col) or 0, #line_text))
  if clamped >= #line_text then
    return start_char, start_char
  end
  -- Byte offset of the next character boundary at/after the cursor char.
  local i = 1
  local byte_end = #line_text
  while i <= #line_text do
    local len = utf8_char_len(line_text, i)
    if clamped < i - 1 + len then
      byte_end = i - 1 + len
      break
    end
    i = i + len
  end
  return start_char, M._byte_to_character(line_text, byte_end, encoding)
end

--- Validate trust for every root this refactoring could touch: the
--- actual client's root_dir, its workspace folders, live workspace
--- folders, and the buffer owner's project root — using live options.
--- `expected_cfg` (from stage 1) must still be the current options table.
--- @return boolean ok, string|nil denied_root
local function validate_trust(client, bufnr, expected_cfg)
  local activation = require('netbeans_lsp.activation')
  local root_mod = require('netbeans_lsp.root')
  local plugin = require('netbeans_lsp')
  local live = (plugin.config and plugin.config.options) or expected_cfg
  if live == nil then
    return false, '(configuration unavailable)'
  end
  if expected_cfg ~= nil and live ~= expected_cfg then
    return false, '(configuration changed)'
  end
  local roots, seen = {}, {}
  local function add(path)
    if type(path) == 'string' and path ~= '' then
      local c = activation.canonical(path)
      if not seen[c] then
        seen[c] = true
        roots[#roots + 1] = c
      end
    end
  end
  local cfg = type(client.config) == 'table' and client.config or {}
  if type(cfg.root_dir) == 'string' then
    add(cfg.root_dir)
  end
  for _, p in ipairs(activation.workspace_folder_paths(cfg.workspace_folders)) do
    add(p)
  end
  -- Runtime workspace folders are LSP {uri, name} objects: the path is
  -- in uri, name is only a display label (never a filesystem path).
  for _, p in ipairs(activation.workspace_folder_paths(client.workspace_folders)) do
    add(p)
  end
  for _, p in ipairs(activation.current_workspace_paths()) do
    add(p)
  end
  local owner = root_mod.resolve(bufnr).root
  if owner ~= nil then
    add(owner)
  end
  for _, root in ipairs(roots) do
    if activation.get_decision(root, live) ~= true then
      return false, root
    end
  end
  return true, nil
end

local function extract(kind, opts)
  opts = opts or {}
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    notify_error('no valid buffer for refactoring')
    return false
  end
  local client = opts.client
  if client == nil then
    client = vim.lsp.get_clients({ name = 'netbeans', bufnr = bufnr })[1]
  end
  if client == nil then
    notify_error('no NetBeans LSP client attached to this buffer')
    return false
  end
  local plugin = require('netbeans_lsp')
  local cfg = (plugin.config and plugin.config.options) or {}
  local buf_name_at_start = vim.api.nvim_buf_get_name(bufnr)
  local trusted, denied = validate_trust(client, bufnr, cfg)
  if not trusted then
    notify(
      ('project is not trusted: %s. Run :NbTrust first.'):format(tostring(denied)),
      vim.log.levels.WARN
    )
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  if vim.api.nvim_get_current_buf() ~= bufnr then
    cursor = { 1, 0 }
  end
  local line_text = vim.api.nvim_buf_get_lines(bufnr, cursor[1] - 1, cursor[1], false)[1] or ''
  local encoding = client.offset_encoding or 'utf-16'
  local start_char, end_char = M._range_for_cursor(line_text, cursor[2] or 0, encoding)
  local command_id = 'nbls.java.refactor.extract.' .. kind
  local params = {
    textDocument = { uri = vim.uri_from_bufnr(bufnr) },
    range = {
      start = { line = cursor[1] - 1, character = start_char },
      ['end'] = { line = cursor[1] - 1, character = end_char },
    },
    context = { diagnostics = {}, only = { 'refactor' }, triggerKind = 2 },
  }
  client:request('textDocument/codeAction', params, function(err, result)
    -- Drop stale responses: buffer gone/renamed or client dead since.
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.api.nvim_buf_get_name(bufnr) ~= buf_name_at_start then
      return
    end
    if client.id ~= nil then
      local live_client = vim.lsp.get_client_by_id(client.id)
      if live_client == nil or live_client:is_stopped() then
        return
      end
    end
    if err ~= nil then
      notify_error('code action request failed: ' .. tostring(err.message or err))
      return
    end
    local action = nil
    for _, candidate in ipairs(result or {}) do
      local cmd = type(candidate.command) == 'table' and candidate.command.command or nil
      if cmd == command_id then
        action = candidate
        break
      end
    end
    if action == nil then
      notify_error(('Extract %s action not available at cursor'):format(kind))
      return
    end
    -- Revalidate all roots with live options immediately before
    -- executing (revocation between stages must abort).
    local trusted2, denied2 = validate_trust(client, bufnr, cfg)
    if not trusted2 then
      notify(
        ('project trust revoked or configuration changed (%s); aborting refactoring'):format(
          tostring(denied2)
        ),
        vim.log.levels.WARN
      )
      return
    end
    client:request('workspace/executeCommand', {
      command = action.command.command,
      arguments = action.command.arguments or {},
    }, function(exec_err, _result)
      if exec_err ~= nil then
        notify_error('refactoring command failed: ' .. tostring(exec_err.message or exec_err))
      end
    end, bufnr)
  end, bufnr)
  return true
end

--- Extract a superclass from the class at the cursor (interactive).
--- @param opts table|nil { bufnr, client }
--- @return boolean
function M.extract_superclass(opts)
  return extract('superclass', opts)
end

--- Extract an interface from the class at the cursor (interactive).
--- @param opts table|nil { bufnr, client }
--- @return boolean
function M.extract_interface(opts)
  return extract('interface', opts)
end

return M
