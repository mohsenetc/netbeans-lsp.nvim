--- Milestone 3 checks: jar:/nbjrt: parsing, source resolution, read-only
--- buffers, and the definition handler.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/archive.lua

local archive = require('netbeans_lsp.archive')

local function uri_to_fname(uri)
  if type(vim.uri) == 'table' and type(vim.uri.to_fname) == 'function' then
    return vim.uri.to_fname(uri)
  end
  return vim.uri_to_fname(uri)
end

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

local function check_contains(name, text, needle)
  check(name, type(text) == 'string' and text:find(needle, 1, true) ~= nil, true)
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

--- Create a zip/jar at `path` containing entries { name -> lines }.
--- Returns true on success. Uses `zip` when available, else python3.
local function make_jar(path, entries)
  local src_dir = vim.fn.tempname()
  vim.fn.mkdir(src_dir, 'p')
  local names = {}
  for name, lines in pairs(entries) do
    write_file(vim.fs.joinpath(src_dir, name), lines)
    names[#names + 1] = name
  end
  table.sort(names)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  if vim.fn.executable('zip') == 1 then
    local args = { 'zip', '-q', '-j', path }
    -- zip with -j stores basenames only; instead run inside src_dir.
    args = { 'zip', '-q', '-r', path }
    for _, name in ipairs(names) do
      args[#args + 1] = name
    end
    local result = vim.system(args, { cwd = src_dir, text = true }):wait()
    return result.code == 0
  elseif vim.fn.executable('python3') == 1 then
    local script = [[
import sys, zipfile
out = sys.argv[1]
with zipfile.ZipFile(out, 'w') as z:
    for name in sys.argv[2:]:
        z.write(name, name)
]]
    local args = { 'python3', '-c', script, path }
    for _, name in ipairs(names) do
      args[#args + 1] = name
    end
    local result = vim.system(args, { cwd = src_dir, text = true }):wait()
    return result.code == 0
  end
  return false
end

-- parse ---------------------------------------------------------------------
local jar = archive.parse('jar:file:/opt/jdk/lib/src.zip!/java.base/java/lang/String.java')
check('jar kind', jar and jar.kind, 'jar')
check('jar container', jar and jar.container, '/opt/jdk/lib/src.zip')
check('jar entry', jar and jar.entry, 'java.base/java/lang/String.java')

local spaced = archive.parse('jar:file:/tmp/with%20space/lib.jar!/demo/Foo.java')
check('jar container percent-decoded', spaced and spaced.container, '/tmp/with space/lib.jar')

local nbjrt = archive.parse('nbjrt:/java.base/java/lang/String.java')
check('nbjrt kind', nbjrt and nbjrt.kind, 'nbjrt')
check('nbjrt module', nbjrt and nbjrt.module, 'java.base')
check('nbjrt path', nbjrt and nbjrt.path, 'java/lang/String.java')

-- NetBeans nbjrt syntax with embedded (spaced) JDK home, issue 4341.
local nb_file = archive.parse('nbjrt:file:/tmp/Test%20JDK/!/modules/java.base/java/lang/String.java')
check('nbjrt-file kind', nb_file and nb_file.kind, 'nbjrt')
check('nbjrt-file jdk_home decoded', nb_file and nb_file.jdk_home, '/tmp/Test JDK')
check('nbjrt-file module', nb_file and nb_file.module, 'java.base')
check('nbjrt-file path', nb_file and nb_file.path, 'java/lang/String.java')

check('file uri is not archive', archive.parse('file:///tmp/Foo.java'), nil)
check('nil uri is not archive', archive.parse(nil), nil)
check('empty jar entry rejected', archive.parse('jar:file:/tmp/x.jar!/'), nil)

-- Synthetic jars -------------------------------------------------------------
local space_dir = vim.fs.joinpath(tmp, 'with space')
local binary_jar = vim.fs.joinpath(space_dir, 'lib.jar')
local sources_jar = vim.fs.joinpath(space_dir, 'lib-sources.jar')
local class_only_jar = vim.fs.joinpath(space_dir, 'class-only.jar')
local src_zip = vim.fs.joinpath(space_dir, 'fake-jdk', 'lib', 'src.zip')

local made = make_jar(binary_jar, {
  ['demo/Foo.class'] = { 'CAFEBABE fake class bytes' },
})
made = make_jar(sources_jar, {
  ['demo/Foo.java'] = { 'package demo;', 'public class Foo {', '  int answer() { return 42; }', '}' },
  ['demo/Uni.java'] = { 'class Uni {', '  String s = "é漢 foo";', '}' },
  ['demo/Uni2.java'] = { 'class Uni2 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni3.java'] = { 'class Uni3 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni5.java'] = { 'class Uni5 {', 'é漢 foo', '}' },
  ['demo/Uni6.java'] = { 'class Uni6 {', 'é漢 foo', '}' },
  ['demo/Uni7.java'] = { 'class Uni7 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni8.java'] = { 'class Uni8 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni9.java'] = { 'class Uni9 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni10.java'] = { 'class Uni10 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni11.java'] = { 'class Uni11 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni12.java'] = { 'class Uni12 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni13.java'] = { 'class Uni13 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni14.java'] = { 'class Uni14 {', '  String s = "é漢 foo";', '  int x;', '}' },
  ['demo/Uni15.java'] = { 'class Uni15 {', '  String s = "é漢 foo";', '  int x;', '}' },
}) and made
made = make_jar(class_only_jar, {
  ['demo/Bar.class'] = { 'CAFEBABE fake class bytes' },
}) and made
made = make_jar(src_zip, {
  ['java.base/java/lang/String.java'] = { 'package java.lang;', 'public final class String {}' },
}) and made
check_true('synthetic jars created', made)

-- resolve_source: jar .java entry -------------------------------------------
local resolved, err = archive.resolve_source(
  archive.parse('jar:file:' .. binary_jar:gsub(' ', '%%20') .. '!/demo/Foo.java'),
  {}
)
-- binary jar has no .java entry, so the sibling sources jar must be used.
check_true('jar resolves via sibling sources', resolved ~= nil)
check('sibling container', resolved and resolved.container, sources_jar)
check('sibling lines', resolved and resolved.lines[2], 'public class Foo {')
check('no error on sibling resolve', err, nil)

-- resolve_source: class entry falls back to source jar ----------------------
local class_resolved = archive.resolve_source(
  archive.parse('jar:file:' .. binary_jar .. '!/demo/Foo.class'),
  {}
)
check_true('class entry resolves to source', class_resolved ~= nil)
check('class entry resolved entry is .java', class_resolved and class_resolved.entry, 'demo/Foo.java')

-- resolve_source: class-only without sibling sources ------------------------
local no_source, no_source_err = archive.resolve_source(
  archive.parse('jar:file:' .. class_only_jar .. '!/demo/Bar.class'),
  {}
)
check('class-only unresolved', no_source, nil)
check_contains('class-only message actionable', no_source_err, 'no source available')
check_contains('class-only message names entry', no_source_err, 'demo/Bar.class')

-- resolve_source: nbjrt via fake JDK src.zip --------------------------------
local fake_jdk = vim.fs.joinpath(space_dir, 'fake-jdk')
local nb_resolved, nb_err = archive.resolve_source(archive.parse('nbjrt:/java.base/java/lang/String.java'), {
  jdk_homes = { fake_jdk },
})
check_true('nbjrt resolves via src.zip', nb_resolved ~= nil)
check('nbjrt lines', nb_resolved and nb_resolved.lines[1], 'package java.lang;')
check('nbjrt no error', nb_err, nil)

local nb_missing, nb_missing_err = archive.resolve_source(
  archive.parse('nbjrt:/java.base/java/util/List.java'),
  { jdk_homes = { fake_jdk } }
)
check('nbjrt missing unresolved', nb_missing, nil)
check_contains('nbjrt missing message names src.zip', nb_missing_err, 'src.zip')

-- open(): read-only buffer, cursor preserved --------------------------------
local uri = 'jar:file:' .. sources_jar .. '!/demo/Foo.java'
local buf, open_err = archive.open(uri, { start = { line = 2, character = 3 } }, {})
check_true('open returns buffer', type(buf) == 'number')
check('open no error', open_err, nil)
if buf then
  check('archive buffer is current', vim.api.nvim_get_current_buf(), buf)
  check('archive buffer buftype', vim.bo[buf].buftype, 'nofile')
  check('archive buffer readonly', vim.bo[buf].readonly, true)
  check('archive buffer not modifiable', vim.bo[buf].modifiable, false)
  check('archive buffer filetype', vim.bo[buf].filetype, 'java')
  local cursor = vim.api.nvim_win_get_cursor(0)
  check('cursor line preserved (1-based)', cursor[1], 3)
  check('cursor column preserved', cursor[2], 3)
  check('buffer line content', vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], 'package demo;')
  -- Reopen reuses the same buffer.
  local again = archive.open(uri, nil, {})
  check('reopen reuses buffer', again, buf)
end

local fail_buf, fail_err = archive.open('jar:file:' .. class_only_jar .. '!/demo/Bar.class', nil, {})
check('open class-only returns nil', fail_buf, nil)
check_contains('open class-only error actionable', fail_err, 'no source available')

-- definition handler ----------------------------------------------------------
local handler = archive.make_handler(function()
  return { jdk_homes = { fake_jdk } }
end)

-- jar: location opens archive buffer.
handler(nil, {
  {
    uri = uri,
    range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 1 } },
  },
}, { method = 'textDocument/definition' }, {})
check('handler opens archive buffer current', vim.api.nvim_get_current_buf(), buf)

-- nbjrt: location opens src.zip buffer.
handler(nil, {
  {
    uri = 'nbjrt:/java.base/java/lang/String.java',
    range = { start = { line = 1, character = 0 }, ['end'] = { line = 1, character = 1 } },
  },
}, { method = 'textDocument/definition' }, {})
local nb_buf = vim.api.nvim_get_current_buf()
check('handler nbjrt buffer name contains entry', vim.api.nvim_buf_get_name(nb_buf):find('String.java', 1, true) ~= nil, true)
check('handler nbjrt cursor line', vim.api.nvim_win_get_cursor(0)[1], 2)

-- file: location delegates to the default handler (opens the real file).
local plain_file = vim.fs.joinpath(tmp, 'Plain.java')
write_file(plain_file, { 'class Plain {}' })
handler(nil, {
  {
    uri = vim.uri_from_fname(plain_file),
    range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 1 } },
  },
}, { method = 'textDocument/definition' }, {})
check('handler delegates file uri', vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()), plain_file)

-- Unresolvable archive location notifies instead of erroring.
handler(nil, {
  {
    uri = 'jar:file:' .. class_only_jar .. '!/demo/Bar.class',
    range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 1 } },
  },
}, { method = 'textDocument/definition' }, {})
check('handler keeps current buffer on failure', vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()), plain_file)

-- position_to_byte: LSP offset encodings ------------------------------------
check('utf16 col on non-ascii line', archive.position_to_byte('é漢 foo', 3, 'utf-16'), 6)
check('utf32 col on non-ascii line', archive.position_to_byte('é漢 foo', 2, 'utf-32'), 5)
check('utf8 col clamps to char boundary', archive.position_to_byte('é漢 foo', 3, 'utf-8'), 2)
check('utf16 col inside astral char clamps to start', archive.position_to_byte('𐍈x', 1, 'utf-16'), 0)
check('utf16 col after astral char', archive.position_to_byte('𐍈x', 2, 'utf-16'), 4)
check('col past end clamps to line end', archive.position_to_byte('abc', 99, 'utf-16'), 3)
check('zero col', archive.position_to_byte('é漢 foo', 0, 'utf-16'), 0)

-- Encoding-aware cursor placement through open() and the handler.
local uni_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni.java'
local uni_buf = archive.open(uni_uri, { start = { line = 1, character = 17 } }, { encoding = 'utf-16' })
check_true('uni open returns buffer', type(uni_buf) == 'number')
if uni_buf then
  local uc = vim.api.nvim_win_get_cursor(0)
  check('utf16 cursor line', uc[1], 2)
  check('utf16 cursor byte col', uc[2], 20)
end
handler(nil, {
  {
    uri = uni_uri,
    range = { start = { line = 1, character = 17 }, ['end'] = { line = 1, character = 18 } },
  },
}, { method = 'textDocument/definition', offset_encoding = 'utf-16' }, {})
local hc = vim.api.nvim_win_get_cursor(0)
check('handler utf16 cursor byte col', hc[2], 20)

-- Buffer hooks for native definition flow (Neovim 0.13 bypasses handlers).
archive.setup_autocmds(function()
  return { jdk_homes = { fake_jdk } }
end)
local hook_jar_buf = vim.fn.bufadd(uni_uri)
vim.fn.bufload(hook_jar_buf)
vim.api.nvim_set_current_buf(hook_jar_buf)
check('buffer hook populates jar buffer', vim.api.nvim_buf_get_lines(hook_jar_buf, 0, 1, false)[1], 'class Uni {')
check('buffer hook buffer buftype', vim.bo[hook_jar_buf].buftype, 'nofile')

local nb_uri = 'nbjrt:file:' .. fake_jdk:gsub(' ', '%%20') .. '!/modules/java.base/java/lang/String.java'
local hook_nb_buf = vim.fn.bufadd(nb_uri)
vim.fn.bufload(hook_nb_buf)
vim.api.nvim_set_current_buf(hook_nb_buf)
check(
  'buffer hook populates nbjrt-file buffer',
  vim.api.nvim_buf_get_lines(hook_nb_buf, 0, 1, false)[1],
  'package java.lang;'
)
-- Genuine-URI scoping: ordinary paths containing URI-like segments are
-- not archive URIs, and editing them preserves their contents.
check('ordinary nbjrt:notes path not genuine', archive._genuine_archive_uri('/tmp/x/nbjrt:notes/Readme.java'), nil)
check('ordinary jar:notes path not genuine', archive._genuine_archive_uri('/tmp/x/jar:notes/Readme.java'), nil)
check_true('jar:file uri genuine', archive._genuine_archive_uri('jar:file:/tmp/x.jar!/demo/Foo.java') ~= nil)
check_true('nbjrt module uri genuine', archive._genuine_archive_uri('nbjrt:/java.base/java/lang/String.java') ~= nil)
check('nbjrt:notes uri not genuine', archive._genuine_archive_uri('nbjrt:notes/Readme.java'), nil)

for _, dirname in ipairs({ 'nbjrt:notes', 'jar:notes' }) do
  local ordinary = vim.fs.joinpath(tmp, dirname, 'Readme.java')
  write_file(ordinary, { 'ordinary file' })
  vim.cmd('edit ' .. vim.fn.fnameescape(ordinary))
  check('ordinary file contents preserved (' .. dirname .. ')', vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], 'ordinary file')
  check('ordinary file buftype untouched (' .. dirname .. ')', vim.bo.buftype, '')
end
-- Existing regular files matching the FULL archive URI shape are ordinary
-- files too (existence wins over URI shape), including via symlinks.
local shaped = vim.fs.joinpath(tmp, 'nbjrt:', 'java.base', 'Readme.java')
write_file(shaped, { 'ordinary file' })
vim.cmd('edit ' .. vim.fn.fnameescape(shaped))
check('genuine-shaped ordinary file preserved', vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], 'ordinary file')
check('genuine-shaped ordinary buftype untouched', vim.bo.buftype, '')
local shaped_jar = vim.fs.joinpath(tmp, 'jar:file:', 'x.jar!', 'demo', 'Foo.java')
write_file(shaped_jar, { 'ordinary file' })
vim.cmd('edit ' .. vim.fn.fnameescape(shaped_jar))
check('jar-shaped ordinary file preserved', vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], 'ordinary file')
check('jar-shaped ordinary buftype untouched', vim.bo.buftype, '')

-- Symlinked ordinary path also preserved.
local link_dir = vim.fs.joinpath(tmp, 'linkdir')
vim.fn.system({ 'ln', '-s', vim.fs.joinpath(tmp, 'nbjrt:notes'), link_dir })
local via_link = vim.fs.joinpath(link_dir, 'Readme.java')
vim.cmd('edit ' .. vim.fn.fnameescape(via_link))
check('symlinked ordinary file preserved', vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], 'ordinary file')

archive.setup_autocmds(function()
  return { jdk_homes = { fake_jdk } }
end)

-- Native conversion path (Neovim 0.13 locations_to_items + quickfix):
-- the archive buffer must be populated BEFORE item conversion so the
-- UTF-16 column converts against the real line, and populating during
-- loading must not corrupt stored item positions for repeat jumps.
local items = vim.lsp.util.locations_to_items({
  {
    uri = uni_uri,
    range = {
      start = { line = 1, character = 17 },
      ['end'] = { line = 1, character = 20 },
    },
  },
  {
    uri = uni_uri,
    range = {
      start = { line = 2, character = 0 },
      ['end'] = { line = 2, character = 1 },
    },
  },
}, 'utf-16')
check('locations_to_items row count', #items, 2)
-- BufAdd pre-population means Neovim's own conversion already sees the
-- real line: text and byte col are correct before any repair.
check('locations_to_items text from populated buffer', items[1].text, '  String s = "é漢 foo";')
check('locations_to_items utf16 col converted by Neovim', items[1].col, 21)
vim.fn.setqflist(items)
vim.cmd('cfirst')
local restored = vim.wait(5000, function()
  local cur = vim.api.nvim_win_get_cursor(0)
  return cur[1] == 2 and cur[2] == 20
end, 50)
check_true('quickfix jump restores cursor in archive buffer', restored)
local stored = vim.fn.getqflist({ items = 1 }).items
check('stored qf item 1 lnum unshifted after jump', stored[1].lnum, 2)
check('stored qf item 2 lnum unshifted after jump', stored[2].lnum, 3)
check('stored qf item text intact after jump', stored[1].text, '  String s = "é漢 foo";')
check('stored qf item col intact after jump', stored[1].col, 21)
vim.cmd('cnext')
local restored2 = vim.wait(5000, function()
  return vim.api.nvim_win_get_cursor(0)[1] == 3
end, 50)
check_true('repeat quickfix jump uses repaired stored item', restored2)
vim.cmd('cfirst')
local restored3 = vim.wait(5000, function()
  local cur = vim.api.nvim_win_get_cursor(0)
  return cur[1] == 2 and cur[2] == 20
end, 50)
check_true('jump back to first item still correct', restored3)

-- Replacement regression: replacing the list before the deferred repair
-- runs must not be overwritten by the stale repair.
local uni2_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni2.java'
local uni2_items = vim.lsp.util.locations_to_items({
  {
    uri = uni2_uri,
    range = {
      start = { line = 1, character = 17 },
      ['end'] = { line = 1, character = 20 },
    },
  },
}, 'utf-16')
vim.fn.setqflist(uni2_items)
vim.cmd('cfirst')
-- Replace the list synchronously, before scheduled repair callbacks run.
vim.fn.setqflist({ {
  filename = uni2_uri,
  lnum = 4,
  col = 1,
  text = 'replacement',
} })
vim.wait(500)
local replaced = vim.fn.getqflist({ items = 1 }).items
check('replacement list item lnum not overwritten', replaced[1].lnum, 4)
check('replacement list item text not overwritten', replaced[1].text, 'replacement')

-- History regression: an older list sharing the archive buffer is also
-- repaired (not left shifted), and the active list jump still lands.
local uni3_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni3.java'
local function uni3_loc(line, char)
  return {
    uri = uni3_uri,
    range = {
      start = { line = line, character = char },
      ['end'] = { line = line, character = char + 1 },
    },
  }
end
vim.fn.setqflist(vim.lsp.util.locations_to_items({ uni3_loc(1, 17) }, 'utf-16'))
local older_id = vim.fn.getqflist({ id = 0 }).id
-- Unrelated location lists between the two quickfix lists: list ids are a
-- shared global counter, so adjacent-id enumeration would miss the older
-- quickfix list (history must be walked by number, verified by id).
for i = 1, 10 do
  vim.fn.setloclist(0, { { filename = uni3_uri, lnum = 1, col = 1, text = 'unrelated loc ' .. i } })
end
vim.fn.setqflist(vim.lsp.util.locations_to_items({ uni3_loc(2, 2) }, 'utf-16'))
vim.cmd('cfirst')
local hist_ok = vim.wait(5000, function()
  return vim.api.nvim_win_get_cursor(0)[1] == 3
end, 50)
check_true('history jump lands on active list item', hist_ok)
local older_items = vim.fn.getqflist({ id = older_id, items = 1 }).items
check('older history list item lnum repaired', older_items[1].lnum, 2)
check('older history list item col repaired', older_items[1].col, 21)

-- Selection preservation: cfirst + cnext synchronously before the deferred
-- repair runs must not be rewound to the captured item.
local uni7_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni7.java'
local uni7_items = vim.lsp.util.locations_to_items({
  {
    uri = uni7_uri,
    range = {
      start = { line = 1, character = 17 },
      ['end'] = { line = 1, character = 20 },
    },
  },
  {
    uri = uni7_uri,
    range = {
      start = { line = 2, character = 2 },
      ['end'] = { line = 2, character = 3 },
    },
  },
}, 'utf-16')
vim.fn.setqflist(uni7_items)
vim.cmd('cfirst')
vim.cmd('cnext')
vim.wait(600)
check('selection preserved after deferred repair', vim.fn.getqflist({ idx = 0 }).idx, 2)
check('cursor follows preserved selection', vim.api.nvim_win_get_cursor(0)[1], 3)

-- In-place replacement (same list id, same buffer/text/col/user_data,
-- only lnum differs) before the deferred tick must not be overwritten:
-- the list changedtick guard detects the edit.
local uni8_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni8.java'
local uni8_items = vim.lsp.util.locations_to_items({
  {
    uri = uni8_uri,
    range = {
      start = { line = 1, character = 17 },
      ['end'] = { line = 1, character = 20 },
    },
  },
}, 'utf-16')
vim.fn.setqflist(uni8_items)
vim.cmd('cfirst')
vim.fn.setqflist({}, 'r', {
  idx = 1,
  items = { {
    filename = uni8_uri,
    lnum = 4,
    col = uni8_items[1].col,
    text = uni8_items[1].text,
    user_data = uni8_items[1].user_data,
  } },
})
vim.wait(600)
local in_place = vim.fn.getqflist({ items = 1 }).items
check('in-place replacement lnum preserved', in_place[1].lnum, 4)
check('in-place replacement col preserved', in_place[1].col, uni8_items[1].col)

-- Same-number replacement with a different real list ID (identical
-- fingerprint otherwise) must not be overwritten either.
local uni10_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni10.java'
local uni10_items = vim.lsp.util.locations_to_items({
  {
    uri = uni10_uri,
    range = {
      start = { line = 1, character = 17 },
      ['end'] = { line = 1, character = 20 },
    },
  },
}, 'utf-16')
vim.fn.setqflist(uni10_items)
vim.cmd('cfirst')
vim.fn.setqflist({ {
  filename = uni10_uri,
  lnum = 4,
  col = uni10_items[1].col,
  text = uni10_items[1].text,
  user_data = uni10_items[1].user_data,
} })
vim.wait(600)
local replaced_list = vim.fn.getqflist({ items = 1 }).items
check('new-list replacement lnum preserved', replaced_list[1].lnum, 4)

-- Repeated conversion of many locations for one URI must not rewrite the
-- already-loaded archive buffer (changedtick unchanged, no warnings).
local uni9_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni9.java'
local function uni9_loc()
  return {
    uri = uni9_uri,
    range = {
      start = { line = 1, character = 17 },
      ['end'] = { line = 1, character = 20 },
    },
  }
end
vim.lsp.util.locations_to_items({ uni9_loc() }, 'utf-16')
local uni9_buf = vim.fn.bufnr(uri_to_fname(uni9_uri))
check_true('uni9 buffer created by first conversion', uni9_buf > 0)
local tick_before = vim.api.nvim_buf_get_changedtick(uni9_buf)
local many = {}
for i = 1, 30 do
  many[i] = uni9_loc()
end
local many_items = vim.lsp.util.locations_to_items(many, 'utf-16')
check('multi-location conversion count', #many_items, 30)
check('multi-location conversion col', many_items[30].col, 21)
check('loaded archive buffer changedtick unchanged', vim.api.nvim_buf_get_changedtick(uni9_buf), tick_before)

-- Cold mixed encoding: fresh archive buffer, UTF-8 location at byte 6 on
-- 'é漢 foo'. Neovim conversion (against the BufAdd-populated buffer) and
-- the stored item after the jump must both use byte column 7.
local uni5_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni5.java'
local function uni5_loc()
  return {
    uri = uni5_uri,
    range = {
      start = { line = 1, character = 6 },
      ['end'] = { line = 1, character = 9 },
    },
  }
end
local cold_items = vim.lsp.util.locations_to_items({ uni5_loc() }, 'utf-8')
check('cold utf-8 conversion col before jump', cold_items[1].col, 7)
check('cold utf-8 conversion text before jump', cold_items[1].text, 'é漢 foo')
vim.fn.setqflist(cold_items)
vim.cmd('cfirst')
local cold_ok = vim.wait(5000, function()
  local cur = vim.api.nvim_win_get_cursor(0)
  return cur[1] == 2 and cur[2] == 6
end, 50)
check_true('cold utf-8 jump lands at byte 6', cold_ok)
check('cold utf-8 stored col after jump', vim.fn.getqflist({ items = 1 }).items[1].col, 7)

-- Empty-buffer conversion (pre-existing empty buffer): conversion sees an
-- empty line, so repair must recompute with the recorded per-result
-- encoding (utf-8), not a fallback utf-16.
local uni6_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni6.java'
local uni6_buf = vim.fn.bufadd(uni6_uri)
vim.fn.bufload(uni6_buf)
vim.b[uni6_buf].netbeans_lsp_archive_loaded = nil
vim.b[uni6_buf].netbeans_lsp_archive_source = nil
vim.b[uni6_buf].netbeans_lsp_prepopulated = nil
local empty_items = vim.lsp.util.locations_to_items({
  {
    uri = uni6_uri,
    range = {
      start = { line = 1, character = 6 },
      ['end'] = { line = 1, character = 9 },
    },
  },
}, 'utf-8')
-- The locations_to_items wrapper pre-populates archive buffers before
-- Neovim converts, so even a pre-existing empty buffer converts correctly.
check('empty buffer conversion col before jump', empty_items[1].col, 7)
vim.fn.setqflist(empty_items)
vim.cmd('cfirst')
local empty_ok = vim.wait(5000, function()
  local cur = vim.api.nvim_win_get_cursor(0)
  return cur[1] == 2 and cur[2] == 6
end, 50)
check_true('empty-conversion jump lands at byte 6', empty_ok)
local empty_stored = vim.fn.getqflist({ items = 1 }).items
check('empty-conversion stored col repaired with recorded utf-8', empty_stored[1].col, 7)
check('empty-conversion stored text repaired', empty_stored[1].text, 'é漢 foo')

-- Cold mix: one list with an ordinary file item plus two fresh archive
-- items; cfirst/cnext/cnext synchronously, overlapping deferred repairs
-- must preserve count, order, and every stored range.
local ordinary_mix = vim.fs.joinpath(tmp, 'Ordinary.java')
write_file(ordinary_mix, { 'class Ordinary {', '  int x;', '}' })
local function uni_loc(uri, line, char)
  return {
    uri = uri,
    range = {
      start = { line = line, character = char },
      ['end'] = { line = line, character = char + 1 },
    },
  }
end
local uni11_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni11.java'
local uni12_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni12.java'
local mix_items = vim.lsp.util.locations_to_items({
  uni_loc(vim.uri_from_fname(ordinary_mix), 1, 2),
  uni_loc(uni11_uri, 1, 17),
  uni_loc(uni12_uri, 1, 17),
}, 'utf-16')
check('cold mix conversion count', #mix_items, 3)
vim.fn.setqflist(mix_items)
vim.cmd('cfirst')
vim.cmd('cnext')
vim.cmd('cnext')
vim.wait(800)
local mix_after = vim.fn.getqflist({ items = 1 }).items
check('cold mix count preserved after repairs', #mix_after, 3)
check('cold mix ordinary item lnum', mix_after[1].lnum, 2)
check('cold mix archive item 1 lnum', mix_after[2].lnum, 2)
check('cold mix archive item 2 lnum', mix_after[3].lnum, 2)
check('cold mix archive item 1 col', mix_after[2].col, 21)
check('cold mix archive item 2 col', mix_after[3].col, 21)
check('cold mix cursor on last selection', vim.api.nvim_win_get_cursor(0)[1], 2)
vim.cmd('cfirst')
vim.cmd('cnext')
vim.wait(800)
check('cold mix revisit archive item 1 cursor', vim.api.nvim_win_get_cursor(0)[1], 2)

-- Location-list history (cold): two loclists for one fresh archive URI;
-- jumping via the newer must also repair the older list's stored range.
local uni13_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni13.java'
vim.fn.setloclist(0, vim.lsp.util.locations_to_items({ uni_loc(uni13_uri, 1, 17) }, 'utf-16'))
local older_loc_nr = vim.fn.getloclist(0, { nr = 0 }).nr
vim.fn.setloclist(0, vim.lsp.util.locations_to_items({ uni_loc(uni13_uri, 1, 17) }, 'utf-16'))
vim.cmd('lfirst')
local loc_ok = vim.wait(5000, function()
  return vim.api.nvim_win_get_cursor(0)[1] == 2
end, 50)
check_true('loclist jump lands on archive line', loc_ok)
local older_loc_items = vim.fn.getloclist(0, { nr = older_loc_nr, items = 1 }).items
check('older loclist item lnum repaired', older_loc_items[1].lnum, 2)
vim.cmd('lolder')
vim.cmd('lfirst')
local loc_ok2 = vim.wait(5000, function()
  return vim.api.nvim_win_get_cursor(0)[1] == 2
end, 50)
check_true('older loclist jump lands correctly after repair', loc_ok2)

-- Direct cold items (no locations_to_items preload): two fresh archive
-- buffers in one list, jumped synchronously; overlapping deferred
-- repairs must both apply (single counted write per repair) and preserve
-- count, ranges, and the final selection.
local uni14_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni14.java'
local uni15_uri = 'jar:file:' .. sources_jar .. '!/demo/Uni15.java'
vim.fn.setqflist({
  { filename = uni14_uri, lnum = 2, col = 21, text = '  String s = "é漢 foo";' },
  { filename = uni15_uri, lnum = 2, col = 21, text = '  String s = "é漢 foo";' },
})
vim.cmd('cfirst')
vim.cmd('cnext')
vim.wait(800)
local direct_items = vim.fn.getqflist({ items = 1 }).items
check('direct cold count preserved', #direct_items, 2)
check('direct cold item 1 lnum repaired', direct_items[1].lnum, 2)
check('direct cold item 2 lnum repaired', direct_items[2].lnum, 2)
check('direct cold item 1 col', direct_items[1].col, 21)
check('direct cold item 2 col', direct_items[2].col, 21)
check('direct cold selection preserved', vim.fn.getqflist({ idx = 0 }).idx, 2)
check('direct cold cursor on second item line', vim.api.nvim_win_get_cursor(0)[1], 2)

archive.setup_autocmds(nil)

-- Archive disabled at config level is covered by init wiring (handler not
-- installed); here the handler factory itself stays opt-in via setup.

vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
