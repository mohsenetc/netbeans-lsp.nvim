--- Milestone 5 checks: interactive refactoring prompt handlers and the
--- Extract Superclass/Interface dispatch.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/refactoring.lua

local refactoring = require('netbeans_lsp.refactoring')
local activation = require('netbeans_lsp.activation')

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

-- _parse_pick ---------------------------------------------------------------------
check('pick single', refactoring._parse_pick('2', 3, {})[1], 2)
check('pick multi', table.concat(refactoring._parse_pick('1,3', 3, {}), ','), '1,3')
check('pick spaces', table.concat(refactoring._parse_pick(' 1  2 ', 3, {}), ','), '1,2')
check('pick empty cancels (Esc)', refactoring._parse_pick('', 3, { 2 }), nil)
check('pick typed default digits', refactoring._parse_pick('2', 3, { 2 })[1], 2)
check('pick out of range invalid', refactoring._parse_pick('4', 3, {}), nil)
check('pick zero invalid', refactoring._parse_pick('0', 3, {}), nil)
check('pick non-numeric invalid', refactoring._parse_pick('abc', 3, {}), nil)
check('pick duplicates deduped', table.concat(refactoring._parse_pick('2,2,1', 3, {}), ','), '2,1')

-- Prompt handlers (stubbed _prompt) ------------------------------------------------
local real_prompt = refactoring._prompt
local function stub_prompt(answer)
  refactoring._prompt = function(_, _)
    return answer
  end
end

stub_prompt('2')
local single = refactoring._show_quick_pick({
  placeHolder = 'Pick one',
  canPickMany = false,
  items = { { label = 'a' }, { label = 'b', picked = true }, { label = 'c' } },
})
check('quickpick single returns list', single and #single, 1)
check('quickpick single item', single and single[1].label, 'b')

stub_prompt('1,3')
local multi = refactoring._show_quick_pick({
  placeHolder = 'Pick many',
  canPickMany = true,
  items = { { label = 'a', picked = true }, { label = 'b' }, { label = 'c' } },
})
check('quickpick multi returns selected items', multi and #multi, 2)
check('quickpick multi first', multi and multi[1].label, 'a')
check('quickpick multi second', multi and multi[2].label, 'c')

-- Esc (empty return) cancels even with preselected items; accepting the
-- defaults is input() returning the default text on Enter.
stub_prompt('')
check(
  'quickpick Esc cancels despite picked defaults',
  refactoring._show_quick_pick({
    canPickMany = true,
    items = { { label = 'a', picked = true }, { label = 'b' } },
  }),
  nil
)
refactoring._prompt = function(_, default)
  return default
end
local defaulted = refactoring._show_quick_pick({
  canPickMany = true,
  items = { { label = 'a', picked = true }, { label = 'b' } },
})
check('quickpick Enter accepts defaults', defaulted and #defaulted, 1)
check('quickpick Enter accepts default item', defaulted and defaulted[1].label, 'a')

stub_prompt('9')
check(
  'quickpick invalid cancels',
  refactoring._show_quick_pick({ items = { { label = 'a' } } }),
  nil
)
check('quickpick empty items cancels', refactoring._show_quick_pick({ items = {} }), nil)

stub_prompt('BaseGreeter')
check(
  'inputbox returns entered value',
  refactoring._show_input_box({ prompt = 'Select class name', value = 'NewClass' }),
  'BaseGreeter'
)
stub_prompt('')
check(
  'inputbox cancel returns nil',
  refactoring._show_input_box({ prompt = 'Select class name', value = 'NewClass' }),
  nil
)
refactoring._prompt = real_prompt

local handlers = refactoring.handlers()
check_true('handlers include showQuickPick', type(handlers['window/showQuickPick']) == 'function')
check_true('handlers include showInputBox', type(handlers['window/showInputBox']) == 'function')

-- Extract dispatch with a fake client ----------------------------------------------
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp
local root = vim.fs.joinpath(tmp, 'proj')
vim.fn.mkdir(vim.fs.joinpath(root, 'src/main/java/demo'), 'p')
vim.fn.writefile({ '<project/>' }, vim.fs.joinpath(root, 'pom.xml'))
local greeter = vim.fs.joinpath(root, 'src/main/java/demo/Greeter.java')
vim.fn.writefile({
  'package demo;',
  '',
  'public class Greeter {',
  '  public String greet(String name) { return "Hello, " + name; }',
  '}',
}, greeter)
local buf = vim.fn.bufadd(greeter)
vim.fn.bufload(buf)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_win_set_cursor(0, { 4, 20 })

local calls = {}
local fake_client = {
  request = function(_, method, params, cb, _bufnr)
    calls[#calls + 1] = { method = method, params = params }
    if method == 'textDocument/codeAction' then
      cb(nil, {
        {
          title = 'Extract Superclass...',
          command = {
            command = 'nbls.java.refactor.extract.superclass',
            arguments = { 'file://' .. greeter, { label = 'Greeter' }, {} },
          },
        },
      })
    else
      cb(nil, true)
    end
    return true, nil
  end,
}

activation.save_trust({ projects = {} })
activation.set_trust(root, true)
local initiated = refactoring.extract_superclass({ bufnr = buf, client = fake_client })
check_true('extract initiated', initiated)
check('codeAction requested first', calls[1] and calls[1].method, 'textDocument/codeAction')
check('codeAction only refactor', calls[1].params.context.only[1], 'refactor')
check('executeCommand requested second', calls[2] and calls[2].method, 'workspace/executeCommand')
check(
  'executeCommand command id',
  calls[2] and calls[2].params.command,
  'nbls.java.refactor.extract.superclass'
)
check(
  'executeCommand arguments passthrough',
  calls[2] and calls[2].params.arguments[1],
  'file://' .. greeter
)

-- Revoked trust refuses before any request.
activation.set_trust(root, false)
calls = {}
local denied = refactoring.extract_superclass({ bufnr = buf, client = fake_client })
check('revoked trust refused', denied, false)
check('revoked trust sends no requests', #calls, 0)
activation.set_trust(root, true)

-- No matching action surfaces an error and does not execute.
local no_action_client = {
  request = function(_, method, params, cb, _bufnr)
    calls[#calls + 1] = { method = method, params = params }
    if method == 'textDocument/codeAction' then
      cb(nil, { { title = 'Other', command = { command = 'other.cmd', arguments = {} } } })
    else
      cb(nil, true)
    end
    return true, nil
  end,
}
calls = {}
local no_action_initiated = refactoring.extract_superclass({ bufnr = buf, client = no_action_client })
check_true('extract with no matching action still initiated lookup', no_action_initiated)
check('no executeCommand without matching action', #calls, 1)

-- Multibyte cursor: codeAction range must use client offset encoding.
local uni_lines = {
  'package demo;',
  '/* é漢 */ public class Greeter {',
  '  public String greet(String name) { return "Hello, " + name; }',
  '}',
}
local uni_file = vim.fs.joinpath(root, 'src/main/java/demo/UniGreeter.java')
vim.fn.writefile(uni_lines, uni_file)
local uni_buf = vim.fn.bufadd(uni_file)
vim.fn.bufload(uni_buf)
vim.api.nvim_set_current_buf(uni_buf)
local greeter_byte_col = uni_lines[2]:find('Greeter', 1, true) - 1
vim.api.nvim_win_set_cursor(0, { 2, greeter_byte_col })
calls = {}
local uni_client = {
  offset_encoding = 'utf-16',
  config = { root_dir = root },
  request = function(_, method, params, cb, _bufnr)
    calls[#calls + 1] = { method = method, params = params }
    if method == 'textDocument/codeAction' then
      cb(nil, {
        {
          title = 'Extract Superclass...',
          command = {
            command = 'nbls.java.refactor.extract.superclass',
            arguments = { 'file://' .. uni_file, {}, {} },
          },
        },
      })
    else
      cb(nil, true)
    end
    return true, nil
  end,
}
activation.set_trust(root, true)
refactoring.extract_superclass({ bufnr = uni_buf, client = uni_client })
check('utf16 range start character', calls[1].params.range.start.character, 22)
check('utf16 range end character', calls[1].params.range['end'].character, 23)
check(
  'utf8 conversion sanity',
  refactoring._byte_to_character(uni_lines[2], greeter_byte_col, 'utf-8'),
  greeter_byte_col
)

-- Parent-root trust: client rooted at a denied parent (native root_dir)
-- with a trusted Maven child owner must be refused before any request.
local parent_root = vim.fs.joinpath(tmp, 'parentproj')
vim.fn.mkdir(parent_root, 'p')
activation.set_trust(parent_root, false)
activation.set_trust(root, true)
calls = {}
local parent_client = {
  offset_encoding = 'utf-16',
  config = { root_dir = parent_root },
  workspace_folders = { { name = parent_root } },
  request = function(_, method, params, cb, _bufnr)
    calls[#calls + 1] = { method = method, params = params }
    cb(nil, {})
    return true, nil
  end,
}
local parent_result = refactoring.extract_superclass({ bufnr = uni_buf, client = parent_client })
check('denied parent root refused', parent_result, false)
check('denied parent sends no requests', #calls, 0)

-- Revocation between codeAction request and reply aborts execution.
calls = {}
local revoke_client = {
  offset_encoding = 'utf-16',
  config = { root_dir = root },
  request = function(_, method, params, cb, _bufnr)
    calls[#calls + 1] = { method = method, params = params }
    if method == 'textDocument/codeAction' then
      activation.set_trust(root, false)
      cb(nil, {
        {
          title = 'Extract Superclass...',
          command = {
            command = 'nbls.java.refactor.extract.superclass',
            arguments = { 'file://' .. uni_file, {}, {} },
          },
        },
      })
    else
      cb(nil, true)
    end
    return true, nil
  end,
}
activation.set_trust(root, true)
refactoring.extract_superclass({ bufnr = uni_buf, client = revoke_client })
local executed = false
for _, call in ipairs(calls) do
  if call.method == 'workspace/executeCommand' then
    executed = true
  end
end
check('revoked mid-flight does not execute', executed, false)
activation.set_trust(root, true)

-- Single-select rejects multiple choices by reprompting; Esc cancels at once.
local prompt_calls = 0
local answer_queue = { '1,2', '2' }
refactoring._prompt = function(_, _)
  prompt_calls = prompt_calls + 1
  return table.remove(answer_queue, 1)
end
local reprompted = refactoring._show_quick_pick({
  canPickMany = false,
  items = { { label = 'a' }, { label = 'b', picked = true } },
})
check('single-select reprompts after multi input', reprompted and reprompted[1].label, 'b')
check('single-select reprompt prompt count', prompt_calls, 2)
prompt_calls = 0
answer_queue = { '' }
local cancelled = refactoring._show_quick_pick({
  canPickMany = false,
  items = { { label = 'a', picked = true } },
})
check('Esc cancels single-select', cancelled, nil)
check('Esc does not reprompt', prompt_calls, 1)
refactoring._prompt = real_prompt

-- Range end at full character boundaries.
check('range on BMP char utf16', table.concat({ refactoring._range_for_cursor('a漢b', 1, 'utf-16') }, ','), '1,2')
check('range on BMP char utf8', table.concat({ refactoring._range_for_cursor('a漢b', 1, 'utf-8') }, ','), '1,4')
check(
  'range on astral char utf16',
  table.concat({ refactoring._range_for_cursor('a𐍈b', 1, 'utf-16') }, ','),
  '1,3'
)
check('range at EOL collapses', table.concat({ refactoring._range_for_cursor('ab', 2, 'utf-16') }, ','), '2,2')

-- Workspace folders: uri is the path, name is only a display label.
local label_client = {
  offset_encoding = 'utf-16',
  config = { root_dir = root },
  workspace_folders = { { uri = 'file://' .. root, name = 'display-label' } },
  request = function(_, method, params, cb, _bufnr)
    calls[#calls + 1] = { method = method, params = params }
    if method == 'textDocument/codeAction' then
      cb(nil, {
        {
          title = 'Extract Superclass...',
          command = {
            command = 'nbls.java.refactor.extract.superclass',
            arguments = { 'file://' .. greeter, {}, {} },
          },
        },
      })
    else
      cb(nil, true)
    end
    return true, nil
  end,
}
activation.set_trust(root, true)
calls = {}
local label_result = refactoring.extract_superclass({ bufnr = buf, client = label_client })
check_true('trusted uri with label name proceeds', label_result)
check('label-name client executed', #calls, 2)

local denied_uri_client = {
  offset_encoding = 'utf-16',
  config = { root_dir = root },
  workspace_folders = { { uri = 'file://' .. parent_root, name = root } },
  request = function(_, method, params, cb, _bufnr)
    calls[#calls + 1] = { method = method, params = params }
    cb(nil, {})
    return true, nil
  end,
}
activation.set_trust(parent_root, false)
calls = {}
local denied_uri_result = refactoring.extract_superclass({ bufnr = buf, client = denied_uri_client })
check('denied uri with trusted display name refused', denied_uri_result, false)
check('denied uri sends no requests', #calls, 0)
activation.set_trust(parent_root, true)

vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
