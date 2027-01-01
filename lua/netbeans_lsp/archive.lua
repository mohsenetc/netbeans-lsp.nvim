--- Dependency/JDK source navigation for NetBeans `jar:` / `nbjrt:` locations
--- (Milestone 3).
---
--- Verified against NetBeans 32.0.1 on macOS ARM64: go-to-definition into a
--- JDK class returns
---   jar:file:<jdk>/lib/src.zip!/java.base/java/lang/String.java
--- and into a dependency with an attached source jar returns
---   jar:file:<m2>/...-sources.jar!/org/apache/commons/lang3/StringUtils.java
--- Other bundles/versions may emit `nbjrt:/<module>/<path>` or
--- `nbjrt:file:<jdk-home>!/modules/<module>/<path>` (NetBeans issue 4341)
--- for JDK sources; those resolve through the same JDK `lib/src.zip`.
--- Neovim 0.13's `vim.lsp.buf.definition()` bypasses client handlers, so
--- archive buffers are also loaded by BufReadCmd/BufEnter hooks
--- (see setup_autocmds).
---
--- Archive entries open in read-only scratch buffers (nothing is written to
--- the checkout). When no source is available the user gets an actionable
--- message instead of a broken buffer. Decompiling class-only entries is
--- not attempted.

local M = {}

local function uri_decode(text)
  -- Percent-decode without treating '+' as space (URI paths, not forms).
  return (text:gsub('%%(%x%x)', function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

--- Parse a jar:/nbjrt: URI.
--- @param uri string|nil
--- @return {kind: string, container: string|nil, entry: string, module: string|nil, path: string|nil}|nil
function M.parse(uri)
  if type(uri) ~= 'string' or uri == '' then
    return nil
  end
  local jar_container, jar_entry = uri:match('^jar:(.-)!(/?.*)$')
  if jar_container ~= nil then
    local container = jar_container
    container = container:gsub('^file://', '')
    container = container:gsub('^file:', '')
    if container == '' then
      return nil
    end
    local entry = uri_decode(jar_entry):gsub('^/', '')
    if entry == '' then
      return nil
    end
    return { kind = 'jar', container = uri_decode(container), entry = entry }
  end
  -- NetBeans nbjrt syntax with an embedded JDK home (upstream issue 4341):
  --   nbjrt:file:/tmp/Test%20JDK/!/modules/java.base/java/lang/String.java
  local nb_jdk, nb_rest = uri:match('^nbjrt:file:(.+)!/(.*)$')
  if nb_jdk ~= nil then
    local jdk_home = uri_decode(nb_jdk):gsub('/$', '')
    local rest = uri_decode(nb_rest):gsub('^modules/', '')
    local module, path = rest:match('^([^/]+)/(.*)$')
    if module ~= nil then
      return { kind = 'nbjrt', entry = rest, module = module, path = path, jdk_home = jdk_home }
    end
    return { kind = 'nbjrt', entry = rest, path = rest, jdk_home = jdk_home }
  end
  local nbjrt_path = uri:match('^nbjrt:/*(.*)$')
  if nbjrt_path ~= nil and nbjrt_path ~= '' then
    local decoded = uri_decode(nbjrt_path):gsub('^modules/', '')
    local module, rest = decoded:match('^([^/]+)/(.*)$')
    if module == nil then
      return { kind = 'nbjrt', entry = decoded, path = decoded }
    end
    return { kind = 'nbjrt', entry = decoded, module = module, path = rest }
  end
  return nil
end

--- Systems available for reading a zip entry (`unzip -p`).
--- @return boolean
local function has_unzip()
  return vim.fn.executable('unzip') == 1
end

--- Read one entry from a jar/zip as a list of lines.
--- @param container string
--- @param entry string
--- @return string[]|nil lines
--- @return string|nil err
function M.read_entry(container, entry)
  if not has_unzip() then
    return nil, 'unzip executable not found; install unzip to open archive sources'
  end
  if vim.fn.filereadable(container) ~= 1 then
    return nil, ('archive not readable: %s'):format(container)
  end
  local result = vim.system({ 'unzip', '-p', container, entry }, { text = true }):wait()
  if result.code ~= 0 then
    return nil, ('entry not found in archive: %s!/%s'):format(container, entry)
  end
  local stdout = result.stdout or ''
  if stdout == '' then
    return {}, nil
  end
  local lines = vim.split(stdout, '\n', { plain = true })
  -- vim.split keeps a trailing empty element for a final newline; drop it.
  if lines[#lines] == '' then
    table.remove(lines)
  end
  for i, line in ipairs(lines) do
    lines[i] = line:gsub('\r$', '')
  end
  return lines, nil
end

local function sibling_sources_jar(container)
  if container:sub(-4) == '.jar' and container:sub(-13) ~= '-sources.jar' then
    return container:sub(1, -5) .. '-sources.jar'
  end
  return nil
end

--- Resolve a parsed location to readable source lines.
--- @param parsed table from M.parse
--- @param opts table|nil { jdk_homes = string[] }
--- @return {container: string, entry: string, lines: string[]}|nil resolved
--- @return string|nil err actionable message when no source is available
function M.resolve_source(parsed, opts)
  opts = opts or {}
  if parsed.kind == 'jar' then
    local container, entry = parsed.container, parsed.entry
    local java_entry = entry:gsub('%.class$', '.java')
    local is_class = java_entry ~= entry
    local lines, err = M.read_entry(container, java_entry)
    if lines ~= nil then
      return { container = container, entry = java_entry, lines = lines }
    end
    local sibling = sibling_sources_jar(container)
    if sibling ~= nil and vim.fn.filereadable(sibling) == 1 then
      local sibling_lines = M.read_entry(sibling, java_entry)
      if sibling_lines ~= nil then
        return { container = sibling, entry = java_entry, lines = sibling_lines }
      end
    end
    if is_class then
      return nil,
        ('no source available for class %s: no .java entry in %s and no readable source jar (%s); download the sources jar or decompile manually'):format(
          entry,
          container,
          sibling or 'no sibling source jar'
        )
    end
    return nil, (err or 'source unavailable') .. ' (requested: ' .. entry .. ')'
  end
  if parsed.kind == 'nbjrt' then
    local homes = {}
    if type(parsed.jdk_home) == 'string' and parsed.jdk_home ~= '' then
      homes[#homes + 1] = parsed.jdk_home
    end
    for _, home in ipairs(opts.jdk_homes or {}) do
      homes[#homes + 1] = home
    end
    local tried = {}
    for _, home in ipairs(homes) do
      if type(home) == 'string' and home ~= '' then
        local src_zip = vim.fs.joinpath(home, 'lib', 'src.zip')
        tried[#tried + 1] = src_zip
        if vim.fn.filereadable(src_zip) == 1 then
          local candidates = {}
          if parsed.module ~= nil and parsed.path ~= nil then
            candidates[#candidates + 1] = parsed.module .. '/' .. parsed.path
          end
          candidates[#candidates + 1] = parsed.entry
          if parsed.path ~= nil then
            candidates[#candidates + 1] = parsed.path
          end
          for _, candidate in ipairs(candidates) do
            local lines = M.read_entry(src_zip, candidate)
            if lines ~= nil then
              return { container = src_zip, entry = candidate, lines = lines }
            end
          end
        end
      end
    end
    return nil,
      ('JDK source not found for %s; no lib/src.zip entry in configured JDK homes (%s)'):format(
        parsed.entry,
        #tried > 0 and table.concat(tried, ', ') or 'none configured'
      )
  end
  return nil, 'unsupported archive location: ' .. tostring(parsed.entry)
end

--- UTF-8 byte length of the character starting at byte offset `i`.
local function utf8_char_len(text, i)
  local byte = text:byte(i)
  if byte < 0x80 then
    return 1
  elseif byte < 0xC0 then
    return 1 -- stray continuation byte; treat as one byte
  elseif byte < 0xE0 then
    return 2
  elseif byte < 0xF0 then
    return 3
  end
  return 4
end

--- Convert an LSP `character` offset (in the given offset encoding) to a
--- 0-based byte column in `line_text`. Offsets landing inside a character
--- clamp to that character's first byte. Unknown encodings follow the
--- utf-16 convention used by Java servers.
--- @param line_text string
--- @param character number
--- @param encoding string|nil 'utf-8'|'utf-16'|'utf-32'
--- @return number byte_col
function M.position_to_byte(line_text, character, encoding)
  character = math.floor(tonumber(character) or 0)
  if character <= 0 then
    return 0
  end
  encoding = encoding or 'utf-16'
  if encoding == 'utf-8' then
    -- character is already a byte offset; clamp down to a char boundary
    -- (a valid column's last consumed byte is ASCII or a continuation
    -- byte, never a multibyte leading byte).
    local byte_col = math.min(character, #line_text)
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
    if character <= units then
      return i - 1
    end
    local len = utf8_char_len(line_text, i)
    local units_of_char
    if encoding == 'utf-32' then
      units_of_char = 1
    else -- utf-16: astral-plane characters are surrogate pairs (2 units)
      local byte = line_text:byte(i)
      units_of_char = (len == 4 and byte >= 0xF0) and 2 or 1
    end
    if character < units + units_of_char then
      -- Offset falls inside this character; clamp to its first byte.
      return i - 1
    end
    units = units + units_of_char
    i = i + len
  end
  return #line_text
end

local function buffer_name(resolved)
  return resolved.container .. '!/' .. resolved.entry
end

--- Open resolved source in a read-only buffer and place the cursor.
--- @param resolved table from resolve_source
--- @param range table|nil LSP range of the requested location
--- @param encoding string|nil LSP offset encoding of range ('utf-16' default)
--- @return integer bufnr
function M.open_resolved(resolved, range, encoding)
  local name = buffer_name(resolved)
  local buf = vim.fn.bufadd(name)
  vim.fn.bufload(buf)
  if vim.b[buf].netbeans_lsp_archive ~= name then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, resolved.lines)
    vim.b[buf].netbeans_lsp_archive = name
  end
  vim.api.nvim_buf_set_option(buf, 'buftype', 'nofile')
  vim.api.nvim_buf_set_option(buf, 'bufhidden', 'hide')
  vim.api.nvim_buf_set_option(buf, 'readonly', true)
  vim.api.nvim_buf_set_option(buf, 'modifiable', false)
  vim.api.nvim_buf_set_option(buf, 'swapfile', false)
  local filetype = resolved.entry:match('%.([^.]+)$')
  if filetype ~= nil then
    vim.api.nvim_buf_set_option(buf, 'filetype', filetype)
  end
  vim.api.nvim_set_current_buf(buf)
  if type(range) == 'table' and type(range.start) == 'table' then
    local line = (tonumber(range.start.line) or 0) + 1
    local line_count = vim.api.nvim_buf_line_count(buf)
    if line > line_count then
      line = line_count
    end
    if line >= 1 then
      local line_text = vim.api.nvim_buf_get_lines(buf, line - 1, line, false)[1] or ''
      local col = M.position_to_byte(line_text, tonumber(range.start.character) or 0, encoding)
      pcall(vim.api.nvim_win_set_cursor, 0, { line, col })
    end
  end
  return buf
end

--- Open an archive URI directly (used by the definition handler and tests).
--- @param uri string
--- @param range table|nil
--- @param opts table|nil { jdk_homes = string[], encoding = string|nil }
--- @return integer|nil bufnr
--- @return string|nil err
function M.open(uri, range, opts)
  local parsed = M.parse(uri)
  if parsed == nil then
    return nil, 'not an archive location: ' .. tostring(uri)
  end
  local resolved, err = M.resolve_source(parsed, opts)
  if resolved == nil then
    return nil, err
  end
  return M.open_resolved(resolved, range, opts and opts.encoding), nil
end

--- Extract the archive URI from a buffer name. bufadd() expands a
--- relative-looking URI against the cwd, so native buffers are named
--- '<cwd>/jar:file:...'; recover the substring starting at the earliest
--- genuine scheme prefix.
--- @param bufname string
--- @return string|nil uri
local function uri_from_bufname(bufname)
  local best = nil
  for _, prefix in ipairs({ 'jar:file:', 'nbjrt:file:', 'nbjrt:/' }) do
    local start = bufname:find(prefix, 1, true)
    if start and (best == nil or start < best) then
      best = start
    end
  end
  return best and bufname:sub(best) or nil
end

--- Stricter recognition than M.parse: a genuine archive URI must be a
--- jar:/nbjrt: URI with an embedded container ('!/...') or a Java-module
--- nbjrt path. Ordinary files whose path merely contains a 'jar:' or
--- 'nbjrt:' segment (e.g. '<tmp>/nbjrt:notes/Readme.java', including via
--- symlinks) are not archive URIs.
--- @param bufname string
--- @return string|nil uri
local function genuine_archive_uri(bufname)
  local uri = uri_from_bufname(bufname)
  if uri == nil then
    return nil
  end
  if uri:sub(1, 9) == 'jar:file:' then
    return uri:find('!/', 1, true) ~= nil and uri or nil
  end
  if uri:sub(1, 11) == 'nbjrt:file:' then
    return uri:find('!/modules/', 1, true) ~= nil and uri or nil
  end
  -- nbjrt:/...
  local rest = uri:sub(8)
  if rest:sub(1, 8) == 'modules/' then
    return uri
  end
  local module = rest:match('^([^/]+)')
  if module ~= nil and module:find('.', 1, true) ~= nil then
    return uri
  end
  return nil
end

M._genuine_archive_uri = genuine_archive_uri

--- List identity: quickfix lists are addressed by id (history included);
--- location lists by owning window id + list id. Captures record both so
--- deferred repair can verify the list was not replaced meanwhile and can
--- repair older history lists too.
--- List identity: lists are addressed by history NUMBER (nr, contiguous
--- per list kind: location-list creations do not consume quickfix numbers)
--- and verified by ID (global counter shared across list kinds, so ids
--- are never arithmetically related between lists).
local LIST_KINDS = {
  {
    kind = 'qf',
    fields = function()
      local ok_nr, nr_info = pcall(vim.fn.getqflist, { nr = 0 })
      local ok_id, id_info = pcall(vim.fn.getqflist, { id = 0 })
      local ok_idx, idx_info = pcall(vim.fn.getqflist, { idx = 0 })
      return {
        nr = ok_nr and nr_info and nr_info.nr or nil,
        id = ok_id and id_info and id_info.id or nil,
        idx = ok_idx and idx_info and idx_info.idx or nil,
      }
    end,
    at_nr = function(nr)
      -- Separate single-purpose queries: combining id=1 with nr in one
      -- what dict makes id act as a selector and match nothing.
      local ok_items, items_info = pcall(vim.fn.getqflist, { nr = nr, items = 1 })
      if not ok_items or items_info == nil or items_info.items == nil or items_info.nr ~= nr then
        return nil, nil, nil
      end
      local ok_id, id_info = pcall(vim.fn.getqflist, { nr = nr, id = 0 })
      local ok_tick, tick_info = pcall(vim.fn.getqflist, { nr = nr, changedtick = 1 })
      return items_info.items,
        (ok_id and id_info and id_info.id or nil),
        (ok_tick and tick_info and tick_info.changedtick or nil)
    end,
    context_bufnr = function()
      local ok, info = pcall(vim.fn.getqflist, { context = 1 })
      local ctx = ok and info and info.context or nil
      return type(ctx) == 'table' and ctx.bufnr or nil
    end,
    set_full = function(items, nr, idx)
      return vim.fn.setqflist({}, 'r', { nr = nr, items = items, idx = idx })
    end,
    set_idx = function(idx)
      return vim.fn.setqflist({}, 'r', { idx = idx })
    end,
  },
  {
    kind = 'loc',
    winid = function()
      return vim.fn.win_getid()
    end,
    fields = function(winid)
      local ok_nr, nr_info = pcall(vim.fn.getloclist, winid, { nr = 0 })
      local ok_id, id_info = pcall(vim.fn.getloclist, winid, { id = 0 })
      local ok_idx, idx_info = pcall(vim.fn.getloclist, winid, { idx = 0 })
      return {
        nr = ok_nr and nr_info and nr_info.nr or nil,
        id = ok_id and id_info and id_info.id or nil,
        idx = ok_idx and idx_info and idx_info.idx or nil,
      }
    end,
    at_nr = function(winid, nr)
      -- NOTE: id=0 must be used here; id=1 biases the query to list id 1.
      local ok, info = pcall(vim.fn.getloclist, winid, { nr = nr, items = 1, id = 0, changedtick = 1 })
      if not ok or info == nil or info.items == nil or info.nr ~= nr then
        return nil, nil, nil
      end
      return info.items, info.id, info.changedtick
    end,
    context_bufnr = function(winid)
      local ok, info = pcall(vim.fn.getloclist, winid, { context = 1 })
      local ctx = ok and info and info.context or nil
      return type(ctx) == 'table' and ctx.bufnr or nil
    end,
    set_full = function(winid, items, nr, idx)
      return vim.fn.setloclist(winid, {}, 'r', { nr = nr, items = items, idx = idx })
    end,
    set_idx = function(winid, idx)
      return vim.fn.setloclist(winid, {}, 'r', { idx = idx })
    end,
  },
}

--- Multi-return safe dispatch (a `cond and f() or g()` shape would
--- truncate f's second/third returns).
local function spec_items_at(spec, winid, nr)
  if spec.kind == 'loc' then
    return spec.at_nr(winid, nr)
  end
  return spec.at_nr(nr)
end

--- Count of list writes made by our own repair, per list key. Captures
--- record the count at capture time so deferred verification can tell
--- our own tick bumps apart from external in-place edits.
local own_list_writes = {}

local function list_key(capture)
  return capture.kind .. ':' .. tostring(capture.winid) .. ':' .. capture.list_nr
end

--- Per-location offset encodings recorded by wrapping
--- vim.lsp.util.locations_to_items (once): its items carry the original
--- location in user_data, and the producing client's encoding is only
--- known at conversion time. Keyed by a serialized location (uri+range)
--- because getqflist returns copies, not the original tables.
local loc_encodings = {}
local loc_wrapper_installed = false

local function location_key(loc)
  if type(loc) ~= 'table' then
    return nil
  end
  local range = loc.range or loc.targetSelectionRange or loc.targetRange
  if type(range) ~= 'table' or type(range.start) ~= 'table' then
    return nil
  end
  local uri = loc.uri or loc.targetUri or ''
  local end_pos = type(range['end']) == 'table' and range['end'] or {}
  return ('%s|%s,%s-%s,%s'):format(
    uri,
    range.start.line,
    range.start.character,
    end_pos.line or -1,
    end_pos.character or -1
  )
end

--- Active resolver (set by setup_autocmds) used to pre-populate archive
--- buffers from inside the locations_to_items wrapper.
local active_resolve_opts = nil

local populate_buffer ---@type function (defined below)

--- Resolve a URI to a buffer on both the Neovim 0.13 vim.uri API and the
--- older vim.uri_to_bufnr() helper.
--- @param uri string
--- @return integer
local function uri_to_buf(uri)
  if type(vim.uri) == 'table' and type(vim.uri.to_buf) == 'function' then
    return vim.uri.to_buf(uri)
  end
  if type(vim.uri_to_bufnr) == 'function' then
    return vim.uri_to_bufnr(uri)
  end
  return vim.fn.bufadd(vim.uri_to_fname(uri))
end

local function ensure_locations_wrapper()
  if loc_wrapper_installed then
    return
  end
  local util = vim.lsp.util
  if type(util) ~= 'table' or type(util.locations_to_items) ~= 'function' then
    return
  end
  local original = util.locations_to_items
  util.locations_to_items = function(locations, encoding)
    -- Pre-populate genuine archive buffers before Neovim converts items
    -- against them: locations_to_items reads buffer lines to compute
    -- byte cols/text, and bufadd() creation fires no BufAdd event, so
    -- without this a cold archive conversion sees an empty line.
    -- Deduped per URI within one call; recording/pre-population only
    -- happen while archive hooks are enabled.
    local enabled = active_resolve_opts ~= nil
    if enabled and type(locations) == 'table' then
      local ok_opts, opts = pcall(active_resolve_opts)
      local seen = {}
      for _, loc in ipairs(locations) do
        local uri = type(loc) == 'table' and (loc.uri or loc.targetUri) or nil
        if
          type(uri) == 'string'
          and not seen[uri]
          and M.parse(uri) ~= nil
          and genuine_archive_uri(uri) ~= nil
        then
          seen[uri] = true
          local ok_buf, buf = pcall(uri_to_buf, uri)
          if ok_buf and type(buf) == 'number' and vim.api.nvim_buf_is_valid(buf) then
            pcall(populate_buffer, buf, vim.api.nvim_buf_get_name(buf), ok_opts and opts or nil, 'add')
          end
        end
      end
    end
    local items = original(locations, encoding)
    if enabled and type(items) == 'table' and type(encoding) == 'string' then
      local recorded = 0
      for _ in pairs(loc_encodings) do
        recorded = recorded + 1
      end
      if recorded > 1024 then
        loc_encodings = {}
      end
      for _, item in ipairs(items) do
        local uri = type(item.user_data) == 'table'
          and (item.user_data.uri or item.user_data.targetUri)
          or nil
        if type(uri) == 'string' and genuine_archive_uri(uri) ~= nil then
          local key = location_key(item.user_data)
          if key ~= nil then
            loc_encodings[key] = encoding
          end
        end
      end
    end
    return items
  end
  loc_wrapper_installed = true
end

--- Undo the shift Vim applies when a BufAdd-prepopulated buffer is
--- cleared for re-reading: stored lnums grow by (prepopulated - 1).
--- Only applied when the result stays a plausible line number.
local function unshift_lnum(lnum, prepopulated)
  if
    type(lnum) == 'number'
    and type(prepopulated) == 'number'
    and prepopulated > 1
    and lnum > prepopulated - 1
  then
    return lnum - (prepopulated - 1)
  end
  return lnum
end

--- Capture every quickfix/location item pointing at `buf`, plus the
--- current item's position, BEFORE the buffer's lines are replaced.
--- Vim shifts stored item line numbers by the line delta when a buffer
--- changes during loading, so both cursor placement and later jumps
--- would otherwise use corrupted positions.
--- @param buf integer
--- @return table[] captures {kind, idx, lnum, col, end_lnum, end_col}
--- @return table|nil current capture
local function capture_list_items(buf)
  local captures, current, context_bufnr = {}, nil, nil
  local prepopulated = vim.b[buf].netbeans_lsp_prepopulated
  for _, spec in ipairs(LIST_KINDS) do
    local winid = spec.kind == 'loc' and spec.winid() or nil
    local fields = spec.kind == 'loc' and spec.fields(winid) or spec.fields()
    local current_nr, current_idx = fields.nr, fields.idx
    if context_bufnr == nil then
      context_bufnr = spec.kind == 'loc' and spec.context_bufnr(winid) or spec.context_bufnr()
    end
    if type(current_nr) == 'number' and current_nr >= 1 then
      -- Walk actual history by number: backwards to nr 1, forwards while
      -- lists exist (capped). Numbers are contiguous per list kind.
      local nrs = {}
      for nr = current_nr, math.max(1, current_nr - 9), -1 do
        nrs[#nrs + 1] = nr
      end
      for nr = current_nr + 1, current_nr + 9 do
        local items = spec_items_at(spec, winid, nr)
        if items == nil then
          break
        end
        nrs[#nrs + 1] = nr
      end
      for _, nr in ipairs(nrs) do
        local items, id, tick = spec_items_at(spec, winid, nr)
        if items ~= nil then
          for idx, item in ipairs(items) do
            if item.bufnr == buf and item.lnum and item.lnum > 0 then
              local capture = {
                kind = spec.kind,
                list_nr = nr,
                list_id = id,
                changedtick = tick,
                own_writes = own_list_writes[spec.kind .. ':' .. tostring(winid) .. ':' .. nr] or 0,
                winid = winid,
                idx = idx,
                lnum = unshift_lnum(item.lnum, prepopulated),
                col = item.col,
                end_lnum = item.end_lnum and unshift_lnum(item.end_lnum, prepopulated) or item.end_lnum,
                end_col = item.end_col,
                user_data = item.user_data,
                text = item.text,
              }
              captures[#captures + 1] = capture
              if nr == current_nr and idx == current_idx then
                current = capture
              end
            end
          end
        end
      end
    end
  end
  return captures, current, context_bufnr
end

--- Window id captured for a loclist kind (first capture of that kind).
local function capture_winid(captures, spec)
  for _, capture in ipairs(captures) do
    if capture.kind == spec.kind and capture.winid then
      return capture.winid
    end
  end
  return spec.winid and spec.winid() or nil
end

--- Deferred repair of captured list items after a populate shifted
--- their stored line numbers. Deferred because writing the list during
--- the jump itself (:cfirst/:lfirst BufEnter) raises E925. One full-list
--- write per list (with selection idx folded in): a {nr, idx, items={one}}
--- write would truncate siblings, and a separate idx-only write would
--- bump the tick again and break overlapping repairs. Tick verification
--- accounts for our own writes via own_list_writes.
--- @param buf integer
--- @param captures table[]
--- @param current table|nil
--- @param context_bufnr integer|nil
local function repair_list_items(buf, captures, current, context_bufnr)
  if #captures == 0 then
    return
  end
  -- Fallback encoding for items converted against an empty line whose
  -- per-result encoding was not recorded: NetBeans client(s) attached to
  -- the requesting buffer (single client is exact; several -> last one).
  local fallback_encoding = 'utf-16'
  local clients = vim.lsp.get_clients(
    context_bufnr and { bufnr = context_bufnr, name = 'netbeans' } or { name = 'netbeans' }
  )
  for _, client in ipairs(clients) do
    if client.offset_encoding then
      fallback_encoding = client.offset_encoding
    end
  end
  vim.schedule(function()
    -- Snapshot selection per list kind so repairs cannot move it (and so
    -- cursor restore can tell whether the user moved meanwhile).
    local selection = {}
    for _, spec in ipairs(LIST_KINDS) do
      local fields = spec.kind == 'loc' and spec.fields(capture_winid(captures, spec)) or spec.fields()
      selection[spec.kind] = fields
    end
    local function encoding_for(capture)
      local key = location_key(capture.user_data)
      return (key and loc_encodings[key]) or fallback_encoding
    end
    -- Snapshot list ticks before any of our own edits in this callback:
    -- a tick different from capture.tick + our writes since capture
    -- means the list was edited externally meanwhile.
    local tick_snapshot = {}
    for _, capture in ipairs(captures) do
      local key = list_key(capture)
      if tick_snapshot[key] == nil then
        for _, spec in ipairs(LIST_KINDS) do
          if spec.kind == capture.kind then
            local _, _, tick = spec_items_at(spec, capture.winid, capture.list_nr)
            tick_snapshot[key] = tick
          end
        end
      end
    end
    -- Group captures by list; one full-list write per list.
    local groups, group_order = {}, {}
    for _, capture in ipairs(captures) do
      local key = list_key(capture)
      if groups[key] == nil then
        groups[key] = { spec = nil, winid = capture.winid, nr = capture.list_nr, captures = {} }
        group_order[#group_order + 1] = key
      end
      local group = groups[key]
      group.captures[#group.captures + 1] = capture
      for _, spec in ipairs(LIST_KINDS) do
        if spec.kind == capture.kind then
          group.spec = spec
        end
      end
    end
    local current_verified = false
    local repaired = {}
    for _, key in ipairs(group_order) do
      local group = groups[key]
      local spec = group.spec
      if spec ~= nil then
        local items, id = spec_items_at(spec, group.winid, group.nr)
        local first = group.captures[1]
        local expected_tick = nil
        if first.changedtick ~= nil then
          expected_tick = first.changedtick + ((own_list_writes[key] or 0) - (first.own_writes or 0))
        end
        local tick_ok = expected_tick == nil
          or tick_snapshot[key] == nil
          or tick_snapshot[key] == expected_tick
        if items ~= nil and id == first.list_id and tick_ok then
          local modified = false
          for _, capture in ipairs(group.captures) do
            local item = items[capture.idx]
            -- Fingerprint guard: buffer, original location, text and
            -- cols must still match the capture. Line numbers are
            -- excluded (the populate shifts them; that is the repair).
            if
              item
              and item.bufnr == buf
              and vim.deep_equal(item.user_data, capture.user_data)
              and (capture.text == nil or capture.text == '' or item.text == capture.text)
              and item.col == capture.col
              and item.end_col == capture.end_col
            then
              item.lnum = capture.lnum
              item.end_lnum = capture.end_lnum
              item.end_col = capture.end_col
              if capture.text == nil or capture.text == '' then
                item.col = capture.col
                local loc = capture.user_data
                local range = type(loc) == 'table'
                  and (loc.range or loc.targetSelectionRange or loc.targetRange)
                  or nil
                if type(range) == 'table' and type(range.start) == 'table' then
                  local line_no = tonumber(range.start.line) or 0
                  local line = vim.api.nvim_buf_get_lines(buf, line_no, line_no + 1, false)[1]
                  if line ~= nil then
                    local encoding = encoding_for(capture)
                    item.col = M.position_to_byte(line, range.start.character, encoding) + 1
                    item.text = line
                    if type(range['end']) == 'table' then
                      local end_line_no = tonumber(range['end'].line) or line_no
                      local end_line =
                        vim.api.nvim_buf_get_lines(buf, end_line_no, end_line_no + 1, false)[1]
                      if end_line ~= nil then
                        item.end_col =
                          M.position_to_byte(end_line, range['end'].character, encoding) + 1
                      end
                    end
                  end
                end
              else
                item.col = capture.col
              end
              repaired[capture] = true
              modified = true
              if current ~= nil and capture == current then
                current_verified = true
                current.col = item.col
                current.lnum = item.lnum
              end
            end
          end
          if modified then
            -- Single write carrying the selection idx for the current
            -- list: one tick bump, counted in own_list_writes, so an
            -- overlapping repair for another buffer on the same list
            -- still verifies against its capture tick.
            local sel = selection[spec.kind]
            local write_idx = nil
            if sel and sel.nr == group.nr and sel.id == first.list_id then
              write_idx = sel.idx
            end
            local ok = false
            if spec.kind == 'loc' then
              ok = pcall(spec.set_full, group.winid, items, group.nr, write_idx)
            else
              ok = pcall(spec.set_full, items, group.nr, write_idx)
            end
            if ok then
              own_list_writes[key] = (own_list_writes[key] or 0) + 1
            end
          end
        end
      end
    end
    -- Cursor: land on the item selected when this callback started (the
    -- user may have advanced the selection synchronously after the jump,
    -- e.g. :cfirst + :cnext; follow that selection, not the capture).
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_get_current_buf() == buf then
      local target = nil
      for _, capture in ipairs(captures) do
        local sel = selection[capture.kind]
        if sel and sel.idx == capture.idx and sel.id == capture.list_id and repaired[capture] then
          target = capture
          break
        end
      end
      if target == nil and current_verified then
        local sel = selection[current.kind]
        if sel == nil or sel.idx == current.idx then
          target = current
        end
      end
      if target ~= nil then
        local line_count = vim.api.nvim_buf_line_count(buf)
        if target.lnum >= 1 and target.lnum <= line_count then
          pcall(vim.api.nvim_win_set_cursor, 0, { target.lnum, math.max((target.col or 1) - 1, 0) })
        end
      end
    end
  end)
end

--- (capture_winid is defined above restore_list_items)

--- Populate `buf` (whose name is an archive URI) with its source lines and
--- mark it read-only. Existing regular files are never intercepted, even
--- when their path merely looks like an archive URI: the built-in read
--- (which already happened by BufEnter time) is left untouched.
--- Modes:
---  'add' (BufAdd): pre-populate at creation so Neovim's own conversion
---        (locations_to_items reading the buffer at jump time, with the
---        producing client's encoding) sees real lines. Records the
---        prepopulated line count for un-shifting later captures; does
---        not set the loaded marker.
---  'enter' (BufEnter): populate (or re-populate if a re-read wiped the
---        lines) and set the loaded marker; captures/repairs list items.
--- @param buf integer
--- @param bufname string
--- @param opts table|nil { jdk_homes = string[] }
--- @param mode string 'add'|'enter'
--- @return boolean populated
populate_buffer = function(buf, bufname, opts, mode)
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local stat = vim.uv.fs_stat(bufname)
  if stat ~= nil and stat.type == 'file' then
    return false
  end
  local uri = genuine_archive_uri(bufname)
  if uri == nil then
    return false
  end
  local resolved = vim.b[buf].netbeans_lsp_archive_source
  local err = nil
  if resolved == nil then
    resolved, err = M.resolve_source(M.parse(uri), opts)
    if resolved ~= nil then
      vim.b[buf].netbeans_lsp_archive_source = resolved
    end
  end
  if mode == 'add' then
    if resolved == nil then
      return false
    end
    -- Already populated with this source: skip touching the buffer at
    -- all (repeated conversions of many locations for one URI must not
    -- rewrite its lines or advance changedtick).
    if vim.b[buf].netbeans_lsp_archive_source ~= nil then
      local count = vim.api.nvim_buf_line_count(buf)
      if count == #resolved.lines and count > 0 then
        local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
        local last = vim.api.nvim_buf_get_lines(buf, count - 1, count, false)[1]
        if first == resolved.lines[1] and last == resolved.lines[count] then
          return true
        end
      end
    end
    -- Mark loaded first (bufload triggers the read path on an empty
    -- buffer); set_lines alone does not make bufloaded() return 1, and
    -- locations_to_items() only uses buffer lines for loaded buffers.
    pcall(vim.fn.bufload, buf)
    vim.api.nvim_buf_set_option(buf, 'readonly', false)
    vim.api.nvim_buf_set_option(buf, 'buftype', 'nofile')
    vim.api.nvim_buf_set_option(buf, 'bufhidden', 'hide')
    vim.api.nvim_buf_set_option(buf, 'swapfile', false)
    vim.api.nvim_buf_set_option(buf, 'modifiable', true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, resolved.lines)
    local filetype = resolved.entry:match('%.([^.]+)$')
    if filetype ~= nil then
      vim.api.nvim_buf_set_option(buf, 'filetype', filetype)
    end
    vim.api.nvim_buf_set_option(buf, 'readonly', true)
    vim.api.nvim_buf_set_option(buf, 'modifiable', false)
    vim.b[buf].netbeans_lsp_prepopulated = #resolved.lines
    return true
  end
  -- enter mode
  if resolved ~= nil and vim.b[buf].netbeans_lsp_archive_loaded ~= nil then
    local count = vim.api.nvim_buf_line_count(buf)
    local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    if count == #resolved.lines and first == resolved.lines[1] then
      return true
    end
  end
  vim.api.nvim_buf_set_option(buf, 'buftype', 'nofile')
  vim.api.nvim_buf_set_option(buf, 'bufhidden', 'hide')
  vim.api.nvim_buf_set_option(buf, 'swapfile', false)
  local captures, current, context_bufnr = {}, nil, nil
  if resolved ~= nil then
    local stored = vim.b[buf].netbeans_lsp_qf_capture
    if type(stored) == 'table' then
      captures, current, context_bufnr = stored.captures or {}, stored.current, stored.context_bufnr
      vim.b[buf].netbeans_lsp_qf_capture = nil
    else
      captures, current, context_bufnr = capture_list_items(buf)
    end
  end
  vim.b[buf].netbeans_lsp_archive_loaded = uri
  if resolved ~= nil then
    vim.api.nvim_buf_set_option(buf, 'modifiable', true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, resolved.lines)
    local filetype = resolved.entry:match('%.([^.]+)$')
    if filetype ~= nil then
      vim.api.nvim_buf_set_option(buf, 'filetype', filetype)
    end
  else
    vim.api.nvim_buf_set_option(buf, 'modifiable', true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '-- ' .. tostring(err) })
    vim.schedule(function()
      vim.notify('NetBeans LSP: ' .. tostring(err), vim.log.levels.WARN)
    end)
  end
  vim.api.nvim_buf_set_option(buf, 'readonly', true)
  vim.api.nvim_buf_set_option(buf, 'modifiable', false)
  repair_list_items(buf, captures, current, context_bufnr)
  return true
end

--- Register BufAdd/BufReadPre/BufEnter hooks so archive URIs opened by
--- Neovim's own definition flow (`vim.lsp.buf.definition()` aggregates
--- results itself on Neovim 0.13 and bypasses client.handlers) also load
--- their source. There is deliberately no BufReadCmd hook: ordinary files
--- keep the built-in read lifecycle untouched, and archive buffers are
--- populated at BufAdd (before conversion) and ensured at BufEnter.
--- Calling with nil `resolve_opts` (archive disabled) only clears the
--- hooks. Re-registering replaces the previous resolver.
--- @param resolve_opts fun(): table|nil
function M.setup_autocmds(resolve_opts)
  local group = vim.api.nvim_create_augroup('netbeans-lsp.nvim-archive', { clear = true })
  active_resolve_opts = resolve_opts
  if resolve_opts == nil then
    return
  end
  ensure_locations_wrapper()
  local function opts_now()
    local ok, opts = pcall(resolve_opts)
    return ok and opts or nil
  end
  local patterns = {
    'jar:file:*',
    'jar:*',
    'nbjrt:file:*',
    'nbjrt:/*',
    '*/jar:file:*',
    '*/nbjrt:file:*',
    '*/nbjrt:/*',
  }
  vim.api.nvim_create_autocmd('BufAdd', {
    group = group,
    pattern = patterns,
    callback = function(args)
      populate_buffer(args.buf, vim.api.nvim_buf_get_name(args.buf), opts_now(), 'add')
    end,
  })
  vim.api.nvim_create_autocmd('BufReadPre', {
    group = group,
    pattern = patterns,
    callback = function(args)
      if genuine_archive_uri(vim.api.nvim_buf_get_name(args.buf)) ~= nil then
        local captures, current, context_bufnr = capture_list_items(args.buf)
        if #captures > 0 or current ~= nil then
          vim.b[args.buf].netbeans_lsp_qf_capture = {
            captures = captures,
            current = current,
            context_bufnr = context_bufnr,
          }
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufEnter', {
    group = group,
    pattern = patterns,
    callback = function(args)
      populate_buffer(args.buf, vim.api.nvim_buf_get_name(args.buf), opts_now(), 'enter')
    end,
  })
end

local function location_uri(loc)
  if type(loc) ~= 'table' then
    return nil, nil
  end
  local uri = loc.uri or loc.targetUri
  local range = loc.range or loc.targetSelectionRange or loc.targetRange
  return uri, range
end

--- Build a textDocument/definition handler that opens jar:/nbjrt:
--- locations as read-only source buffers and delegates everything else
--- to Neovim's default definition handler.
--- @param resolve_opts fun(): table|nil returns { jdk_homes = string[] }
--- @return fun(err, result, ctx, config)
function M.make_handler(resolve_opts)
  local handler ---@type function
  handler = function(err, result, ctx, config)
    if err ~= nil or result == nil then
      local builtin = vim.lsp.handlers['textDocument/definition']
      if builtin ~= nil and builtin ~= handler then
        return builtin(err, result, ctx, config)
      end
      return
    end
    local locations = type(result) == 'table' and result or {}
    if locations.uri ~= nil or locations.targetUri ~= nil then
      locations = { locations }
    end
    for _, loc in ipairs(locations) do
      local uri, range = location_uri(loc)
      if uri ~= nil and M.parse(uri) ~= nil then
        local opts = type(resolve_opts) == 'function' and resolve_opts() or nil
        opts = vim.tbl_extend('force', {}, opts or {})
        local client = ctx and ctx.client_id and vim.lsp.get_client_by_id(ctx.client_id) or nil
        opts.encoding = (ctx and ctx.offset_encoding) or (client and client.offset_encoding) or 'utf-16'
        local ok, open_err = M.open(uri, range, opts)
        if ok == nil then
          vim.notify('NetBeans LSP: ' .. tostring(open_err), vim.log.levels.WARN)
        end
        return
      end
    end
    local builtin = vim.lsp.handlers['textDocument/definition']
    if builtin ~= nil and builtin ~= handler then
      return builtin(err, result, ctx, config)
    end
    -- Neovim >= 0.11 registers no default definition handler and removed
    -- util.jump_to_location; show_document is the supported fallback.
    local first = locations[1]
    if first ~= nil then
      local uri, range = location_uri(first)
      if uri ~= nil and type(vim.lsp.util.show_document) == 'function' then
        pcall(
          vim.lsp.util.show_document,
          { uri = uri, range = range },
          (ctx and ctx.offset_encoding) or 'utf-16'
        )
      end
    end
  end
  return handler
end

return M
