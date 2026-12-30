--- Real NetBeans integration scenario runner used by tests/real_integration.sh.
--- Requires NB_LSP_LAUNCHER (real nbcode) and NB_LSP_JDK_HOME (server JDK 21+).
--- Environment:
---   NB_REAL_SCENARIO   maven | gradle | nested | warm1 | warm2 | lombok
---   NB_REAL_PROJECT    copied fixture project root
---   NB_REAL_JAVA_REL   relative Java source path (default src/main/java/demo/App.java)
---   NB_REAL_UNRELATED_REPO optional unrelated Git repository path for nested scenario
---   NB_REAL_EXPECTED_GRADLE_VERSION optional expected Gradle version for gradle scenario
---   NB_REAL_EXPECTED_GRADLE_JAVA_MAJOR optional expected Gradle JDK major
---   NB_REAL_GRADLE_MARKER optional file written by build.gradle during import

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

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

local repo = vim.env.NB_LSP_REPO
  or vim.uv.fs_realpath(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'):match('^(.*)/tests/[^/]+$') or '.')
if type(repo) == 'string' and repo ~= '' then
  vim.opt.rtp:prepend(repo)
end

local scenario = vim.env.NB_REAL_SCENARIO or ''
local project_root = vim.uv.fs_realpath(vim.env.NB_REAL_PROJECT) or vim.env.NB_REAL_PROJECT
local java_rel = vim.env.NB_REAL_JAVA_REL or 'src/main/java/demo/App.java'

local plugin = require('netbeans_lsp')
local activation = require('netbeans_lsp.activation')
local progress = require('netbeans_lsp.progress')
local state = require('netbeans_lsp.state')
local index = require('netbeans_lsp.index')
local status = require('netbeans_lsp.status')

activation.save_trust({ projects = {} })
activation.set_trust(project_root, true)

local setup_opts = {
  profile = 'core',
  launcher = vim.env.NB_LSP_LAUNCHER,
  jdk_home = vim.env.NB_LSP_JDK_HOME,
  auto_install = false,
  progress = false,
  index = { enabled = vim.env.NB_REAL_INDEX ~= '0' },
  activation = { trust = true },
}
if type(vim.env.NB_LSP_GRADLE_JDK_HOME) == 'string' and vim.env.NB_LSP_GRADLE_JDK_HOME ~= '' then
  setup_opts.gradle_jdk = vim.env.NB_LSP_GRADLE_JDK_HOME
end
if scenario == 'debug' or scenario == 'junit' then
  setup_opts.dap = { enabled = true, preset = true }
  -- Real nvim-dap cloned by the runner; must be on rtp before setup() so
  -- the integration registers its adapter and socket transport activates.
  local dap_dir = vim.env.NB_REAL_DAP_DIR
  if type(dap_dir) == 'string' and dap_dir ~= '' then
    vim.opt.rtp:prepend(dap_dir)
  end
end
plugin.setup(setup_opts)
check('setup has no error', plugin.config.setup_error, nil)
check_true('launcher version detected', type(plugin.config.launcher_version) == 'string' and plugin.config.launcher_version ~= '')

local function canonical(path)
  return activation.canonical(path)
end

local function open_java(path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd('noautocmd setlocal filetype=java')
  end)
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  return buf
end

local function client_at(root)
  local target = canonical(root)
  for _, client in ipairs(vim.lsp.get_clients({ name = 'netbeans' })) do
    local raw = type(client.config) == 'table' and client.config.root_dir or nil
    if type(raw) == 'string' and canonical(raw) == target then
      return client
    end
  end
  return nil
end

local function wait_indexed(root, timeout)
  local found
  local ready = vim.wait(timeout or 90000, function()
    found = client_at(root)
    if not found then
      return false
    end
    local st = progress.client_state(found.id)
    return st ~= nil and st.indexed == true
  end, 100)
  return ready, found
end

local function stop_clients(timeout)
  local clients = vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true })
  if #clients == 0 then
    return true
  end
  local ids = {}
  for _, client in ipairs(clients) do
    ids[client.id] = true
    client:stop(3000)
  end
  return vim.wait(timeout or 10000, function()
    for id in pairs(ids) do
      if vim.lsp.get_client_by_id(id) or state.for_client(id) then
        return false
      end
    end
    return true
  end, 50)
end

local function diagnostic_errors(buf)
  local count = 0
  for _, diagnostic in ipairs(vim.diagnostic.get(buf)) do
    if diagnostic.severity == vim.diagnostic.severity.ERROR then
      count = count + 1
    end
  end
  return count
end

local function wait_diagnostic_state(buf, want_error, timeout)
  if want_error then
    return vim.wait(timeout or 45000, function()
      return diagnostic_errors(buf) > 0
    end, 100)
  end
  return vim.wait(timeout or 45000, function()
    return diagnostic_errors(buf) == 0
  end, 100)
end

local function diagnostic_predicate(buf, want_error)
  local errors = diagnostic_errors(buf)
  if want_error then
    return errors > 0
  end
  return errors == 0
end

local function self_check_diagnostic_predicates()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'class Empty {}' })
  check('diagnostic predicate rejects zero errors when error expected', diagnostic_predicate(buf, true), false)
  check('diagnostic predicate accepts zero errors when expecting clear', diagnostic_predicate(buf, false), true)
  local ns = vim.api.nvim_create_namespace('nb-real-diagnostic-self-check')
  vim.diagnostic.set(ns, buf, {
    { lnum = 0, col = 0, severity = vim.diagnostic.severity.ERROR, message = 'probe' },
  })
  check('diagnostic predicate detects an actual error', diagnostic_predicate(buf, true), true)
  check('diagnostic predicate rejects errors when expecting clear', diagnostic_predicate(buf, false), false)
  vim.diagnostic.reset(ns, buf)
  vim.api.nvim_buf_delete(buf, { force = true })
end

local function read_key_values(path)
  local out = {}
  if type(path) ~= 'string' or path == '' or vim.fn.filereadable(path) ~= 1 then
    return out
  end
  for _, line in ipairs(vim.fn.readfile(path)) do
    local key, value = line:match('^([^=]+)=(.*)$')
    if key then
      out[key] = value
    end
  end
  return out
end

self_check_diagnostic_predicates()

local function find_position(buf, needle, occurrence)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local seen = 0
  for index_line, line in ipairs(lines) do
    local init = 1
    while true do
      local start_index = line:find(needle, init, true)
      if not start_index then
        break
      end
      seen = seen + 1
      if seen == (occurrence or 1) then
        return index_line - 1, start_index - 1
      end
      init = start_index + #needle
    end
  end
  return nil, nil
end

local function request_with_retry(client, method, params, bufnr, timeout, retries)
  for _ = 1, retries or 4 do
    local response, err = client:request_sync(method, params, timeout or 20000, bufnr)
    if response and not response.err and response.result ~= nil then
      return response.result
    end
    local _ = err
    vim.wait(500)
  end
  return nil
end

local function position_params(buf, line, character)
  return {
    textDocument = { uri = vim.uri_from_bufnr(buf) },
    position = { line = line, character = character },
  }
end

local function location_uri(result)
  if type(result) ~= 'table' then
    return nil
  end
  if type(result.uri) == 'string' then
    return result.uri
  end
  if type(result.targetUri) == 'string' then
    return result.targetUri
  end
  if result[1] then
    return location_uri(result[1])
  end
  return nil
end

local function completion_labels(result)
  local labels = {}
  if type(result) ~= 'table' then
    return labels
  end
  local items = result.items or result
  if type(items) ~= 'table' then
    return labels
  end
  for _, item in ipairs(items) do
    if type(item) == 'table' and type(item.label) == 'string' then
      labels[#labels + 1] = item.label
    end
  end
  return labels
end

local function has_label(labels, wanted)
  for _, label in ipairs(labels) do
    if label == wanted or label:find(wanted, 1, true) ~= nil then
      return true
    end
  end
  return false
end

local function check_no_ide_metadata(root)
  local found = vim.fn.systemlist({
    'find',
    root,
    '-name',
    '.netbeans',
    '-o',
    '-name',
    'nbproject',
    '-o',
    '-name',
    '.idea',
    '-o',
    '-name',
    '.classpath',
    '-o',
    '-name',
    '.project',
  })
  check('no IDE metadata created in project', #found, 0)
end

local function verify_editing_features(client, buf)
  local definition_line, definition_char = find_position(buf, 'greeter.greet', 1)
  check_true('definition target position found', definition_line ~= nil)
  if definition_line then
    local definition = request_with_retry(
      client,
      'textDocument/definition',
      position_params(buf, definition_line, (definition_char or 0) + #'greeter.'),
      buf,
      20000,
      4
    )
    local uri = location_uri(definition)
    check_true('definition resolves Greeter.java', type(uri) == 'string' and vim.uri_to_fname(uri):find('Greeter.java', 1, true) ~= nil)
  end

  local hover_line, hover_char = find_position(buf, 'greet', 1)
  if hover_line then
    local hover = request_with_retry(
      client,
      'textDocument/hover',
      position_params(buf, hover_line, (hover_char or 0) + 1),
      buf,
      20000,
      4
    )
    check_true('hover returns contents', hover ~= nil and hover.contents ~= nil)
  end

  -- Completion on a temporary member access expression inside main().
  local original = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local modified = vim.deepcopy(original)
  local probe_line = '    greeter.'
  table.insert(modified, #original - 1, probe_line)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, modified)
  local completion = request_with_retry(
    client,
    'textDocument/completion',
    position_params(buf, #original - 2, #probe_line),
    buf,
    20000,
    4
  )
  local labels = completion_labels(completion)
  check_true('completion includes Greeter.greet', has_label(labels, 'greet'))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, original)
  vim.wait(500)
end

local function verify_live_diagnostics(buf)
  local baseline = diagnostic_errors(buf)
  local original = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local modified = vim.deepcopy(original)
  table.insert(modified, #original, '  int broken = "not an int";')
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, modified)
  local appeared = vim.wait(45000, function()
    return diagnostic_errors(buf) > baseline
  end, 100)
  check_true('live diagnostic error appears', appeared)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, original)
  local cleared = vim.wait(45000, function()
    return diagnostic_errors(buf) <= baseline
  end, 100)
  check_true('live diagnostic clears back to baseline', cleared)
end

local function scenario_maven()
  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 90000)
  check_true('Maven client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  check('client root is Maven project', canonical(client.config.root_dir), canonical(project_root))
  local info = status.collect({ bufnr = buf })
  check('status server running', info.server.label, 'Running')
  check('status project root', info.project.root, canonical(project_root))
  check('status build system kind', info.build_system.kind, 'maven')
  check('status Java target', info.java_target.label, '17')
  check('status indexing complete', info.indexing.label, 'Complete')
  check_true('initial diagnostics have no errors', wait_diagnostic_state(buf, false, 30000))
  verify_editing_features(client, buf)
  verify_live_diagnostics(buf)
  check_no_ide_metadata(project_root)
  check('client stops cleanly', stop_clients(10000), true)
end

local function scenario_gradle()
  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 120000)
  check_true('Gradle client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  check('client root is Gradle project', canonical(client.config.root_dir), canonical(project_root))
  local info = status.collect({ bufnr = buf })
  check('status server running', info.server.label, 'Running')
  check('status project root', info.project.root, canonical(project_root))
  check('status build system kind', info.build_system.kind, 'gradle')
  check_contains('status build system has Gradle version', info.build_system.label, 'Gradle')
  local expected_version = vim.env.NB_REAL_EXPECTED_GRADLE_VERSION
  if type(expected_version) == 'string' and expected_version ~= '' then
    check('status Gradle version matches wrapper properties', info.build_system.version, expected_version)
    local marker_path = vim.env.NB_REAL_GRADLE_MARKER
    if type(marker_path) == 'string' and marker_path ~= '' then
      vim.wait(15000, function()
        return vim.fn.filereadable(marker_path) == 1
      end, 100)
    end
    local marker = read_key_values(marker_path)
    check('real Gradle build executed during import', next(marker) ~= nil, true)
    check('effective Gradle version from real import', marker.gradleVersion, expected_version)
    local expected_major = vim.env.NB_REAL_EXPECTED_GRADLE_JAVA_MAJOR
    if type(expected_major) == 'string' and expected_major ~= '' then
      check('status Gradle JDK major', tostring(info.gradle_jdk.major), expected_major)
      check('effective Gradle Java major from real import', marker.javaMajor, expected_major)
      check_true('effective Gradle Java version recorded', type(marker.javaVersion) == 'string' and marker.javaVersion ~= '')
    end
  end
  check('status Java target', info.java_target.label, '17')
  check_true('initial diagnostics have no errors', wait_diagnostic_state(buf, false, 30000))
  verify_live_diagnostics(buf)
  check_no_ide_metadata(project_root)
  check('client stops cleanly', stop_clients(10000), true)
end

local function scenario_nested()
  local unrelated_repo = vim.env.NB_REAL_UNRELATED_REPO
  if type(unrelated_repo) == 'string' and unrelated_repo ~= '' then
    local activated = activation.activate(unrelated_repo, plugin.config.options, { ui_available = false })
    check('unrelated Git repository does not activate', activated, false)
    vim.wait(500)
    check('unrelated repository starts no client', #vim.lsp.get_clients({ name = 'netbeans', _uninitialized = true }), 0)
  end

  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 90000)
  check_true('nested Maven client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  check('nested client root is nested project', canonical(client.config.root_dir), canonical(project_root))
  local info = status.collect({ bufnr = buf })
  check('nested status project root', info.project.root, canonical(project_root))
  check('nested status build kind', info.build_system.kind, 'maven')
  check('only one nested client', #vim.lsp.get_clients({ name = 'netbeans' }), 1)
  check_no_ide_metadata(project_root)
  check('nested client stops cleanly', stop_clients(10000), true)
end

local function scenario_warm(cold)
  local java_file = vim.fs.joinpath(project_root, java_rel)
  local _ = open_java(java_file)
  local ready, client = wait_indexed(project_root, 90000)
  check_true('warm scenario client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  local session = state.for_client(client.id)
  check_true('session state present', session ~= nil)
  if not session then
    return
  end
  if cold then
    check('cold session persistent', session.index_mode, 'persistent')
    check('cold session cache misses', session.cache_hit, false)
    check_true('cold cache directory exists', type(session.cache_dir) == 'string' and vim.fn.isdirectory(session.cache_dir) == 1)
    if type(session.cache_dir) == 'string' then
      write_file(vim.fs.joinpath(session.cache_dir, 'real-integration-sentinel.dat'), { 'kept' })
    end
  else
    check('warm session persistent', session.index_mode, 'persistent')
    check('warm session reuses cache', session.cache_hit, true)
    check(
      'warm session preserves cache sentinel',
      type(session.cache_dir) == 'string'
        and vim.fn.filereadable(vim.fs.joinpath(session.cache_dir, 'real-integration-sentinel.dat')) == 1,
      true
    )
    local metadata = index.metadata(project_root)
    check('warm cache ready metadata', metadata and metadata.ready, true)
    check_true('warm cache opens recorded', metadata and type(metadata.opens) == 'number' and metadata.opens >= 2)
  end
  check('warm client stops cleanly', stop_clients(10000), true)
  check_true('warm metadata ready after stop', (function()
    local metadata = index.metadata(project_root)
    return metadata ~= nil and metadata.ready == true and metadata.clean_exit == true
  end)())
end

local function scenario_lombok()
  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 120000)
  check_true('Lombok client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  -- Allow annotation processing / diagnostics publication to settle.
  vim.wait(1500)
  check_true('Lombok generated members resolve without errors', wait_diagnostic_state(buf, false, 45000))
  local definition_line, definition_char = find_position(buf, 'user.getName', 1)
  check_true('Lombok getName target position found', definition_line ~= nil)
  if definition_line then
    local definition = request_with_retry(
      client,
      'textDocument/definition',
      position_params(buf, definition_line, (definition_char or 0) + #'user.' + 1),
      buf,
      30000,
      4
    )
    -- Generated Lombok accessors may resolve to User.java or a generated location.
    local uri = location_uri(definition)
    check_true('Lombok getName request resolves', type(uri) == 'string' and uri ~= '')
  end

  local original = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local modified = vim.deepcopy(original)
  local probe_line = '    user.'
  table.insert(modified, #original - 1, probe_line)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, modified)
  local completion = request_with_retry(
    client,
    'textDocument/completion',
    position_params(buf, #original - 2, #probe_line),
    buf,
    30000,
    5
  )
  local labels = completion_labels(completion)
  check_true('Lombok completion includes getName', has_label(labels, 'getName'))
  check_true('Lombok completion includes setName', has_label(labels, 'setName'))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, original)
  vim.wait(1000)
  check_true('Lombok diagnostics stay clear after completion probe', wait_diagnostic_state(buf, false, 30000))
  check_no_ide_metadata(project_root)
  check('Lombok client stops cleanly', stop_clients(10000), true)
end

local function scenario_archive()
  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 120000)
  check_true('archive client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  local archive = require('netbeans_lsp.archive')
  local handler = client.handlers and client.handlers['textDocument/definition'] or nil
  check_true('archive definition handler installed on client', type(handler) == 'function')
  if type(handler) ~= 'function' then
    check('archive client stops cleanly', stop_clients(10000), true)
    return
  end
  local function definition_at(needle, offset)
    local line, col = find_position(buf, needle, 1)
    if not line then
      return nil
    end
    return request_with_retry(
      client,
      'textDocument/definition',
      position_params(buf, line, (col or 0) + (offset or 1)),
      buf,
      30000,
      4
    )
  end
  local function invoke(result)
    handler(nil, result, {
      client_id = client.id,
      method = 'textDocument/definition',
      offset_encoding = 'utf-16',
    }, {})
  end
  -- Exercise Neovim's native definition flow, which aggregates results
  -- itself and bypasses client.handlers on Neovim 0.13: archive buffers
  -- must still load through the plugin's buffer hooks.
  local function native_definition(needle, offset, expect_suffix)
    vim.api.nvim_set_current_buf(buf)
    local line, col = find_position(buf, needle, 1)
    if not line then
      return false
    end
    vim.api.nvim_win_set_cursor(0, { line + 1, (col or 0) + (offset or 1) })
    vim.lsp.buf.definition()
    local reached = vim.wait(30000, function()
      local name = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
      return name:find(expect_suffix, 1, true) ~= nil and vim.api.nvim_buf_line_count(0) > 1
    end, 100)
    if reached then
      -- Archive cursor restoration is deferred to the next main-loop tick.
      vim.wait(500)
    end
    return reached
  end
  local function buffer_contains(needle)
    for _, line in ipairs(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false)) do
      if line:find(needle, 1, true) ~= nil then
        return true
      end
    end
    return false
  end

  -- JDK class: NetBeans returns a jar:...src.zip location.
  local string_def = definition_at('String message', #'String')
  local string_uri = location_uri(string_def)
  check_true(
    'String definition is a JDK src.zip jar location',
    type(string_uri) == 'string' and string_uri:find('src.zip', 1, true) ~= nil
  )
  check_true('String definition parses as archive', archive.parse(string_uri) ~= nil)
  invoke(string_def)
  check_true('native definition opens JDK source buffer', native_definition('String message', #'String', 'String.java'))
  local string_buf = vim.api.nvim_get_current_buf()
  check('String archive buffer is read-only nofile', vim.bo[string_buf].buftype, 'nofile')
  check('String archive buffer not modifiable', vim.bo[string_buf].modifiable, false)
  check_true('String archive buffer holds JDK source', buffer_contains('class String'))
  local string_range = string_def and string_def[1] and string_def[1].range or nil
  if string_range then
    check('String cursor at requested line', vim.api.nvim_win_get_cursor(0)[1], string_range.start.line + 1)
  end

  -- Dependency class with attached source jar.
  local utils_def = definition_at('StringUtils.capitalize', #'StringUtils')
  local utils_uri = location_uri(utils_def)
  check_true(
    'StringUtils definition is a sources jar location',
    type(utils_uri) == 'string' and utils_uri:find('StringUtils.java', 1, true) ~= nil
  )
  invoke(utils_def)
  check_true(
    'native definition opens dependency source buffer',
    native_definition('StringUtils.capitalize', #'StringUtils', 'StringUtils.java')
  )
  local utils_buf = vim.api.nvim_get_current_buf()
  check('StringUtils archive buffer is read-only nofile', vim.bo[utils_buf].buftype, 'nofile')
  check_true('StringUtils buffer name is the sources jar entry', vim.api.nvim_buf_get_name(utils_buf):find('StringUtils.java', 1, true) ~= nil)
  check_true('StringUtils buffer holds dependency source', buffer_contains('class StringUtils'))

  -- Nonzero UTF-16 column: target line has non-ASCII before the identifier,
  -- so the byte column must differ from the UTF-16 column.
  local cafe_def = definition_at('café', 1)
  local cafe_uri = location_uri(cafe_def)
  check_true(
    'café definition resolves to Uni.java',
    type(cafe_uri) == 'string' and cafe_uri:find('Uni.java', 1, true) ~= nil
  )
  local cafe_range = cafe_def and cafe_def[1] and cafe_def[1].range or nil
  if cafe_range then
    local uni_lines = vim.fn.readfile(vim.fs.joinpath(project_root, 'src/main/java/demo/Uni.java'))
    local target_line = uni_lines[cafe_range.start.line + 1] or ''
    local expected_byte = archive.position_to_byte(target_line, cafe_range.start.character, 'utf-16')
    check_true('café target column needs utf-16 conversion', expected_byte ~= cafe_range.start.character)
    check_true('native definition opens Uni.java', native_definition('café', 1, 'Uni.java'))
    local cur = vim.api.nvim_win_get_cursor(0)
    check('café cursor line', cur[1], cafe_range.start.line + 1)
    check('café cursor byte column from utf-16', cur[2], expected_byte)
    -- Repeat jump lands identically (stored range not corrupted).
    check_true('repeat native definition opens Uni.java', native_definition('café', 1, 'Uni.java'))
    local cur2 = vim.api.nvim_win_get_cursor(0)
    check('café repeat cursor line', cur2[1], cafe_range.start.line + 1)
    check('café repeat cursor byte column', cur2[2], expected_byte)
  end

  -- Local definition in a spaced project path still delegates to a file.
  local local_def = definition_at('greeter.greet', #'greeter.')
  invoke(local_def)
  check_true('native definition opens local Greeter.java', native_definition('greeter.greet', #'greeter.', 'Greeter.java'))
  local local_buf = vim.api.nvim_get_current_buf()
  check_true(
    'local definition delegates to Greeter.java file',
    vim.api.nvim_buf_get_name(local_buf):find('Greeter.java', 1, true) ~= nil
  )

  check_no_ide_metadata(project_root)
  check('archive client stops cleanly', stop_clients(10000), true)
end

local function scenario_debug()
  -- Real nvim-dap (cloned by the runner into NB_REAL_DAP_DIR, prepended to
  -- rtp at the top of this file) driving NetBeans' embedded java+ adapter
  -- in the socket-mode server process.
  local dap = require('dap')
  local dap_int = require('netbeans_lsp.integrations.dap')
  local output_texts = {}
  dap.listeners.after.event_output['nb_real_scenario'] = function(_, body)
    if body and body.output then
      output_texts[#output_texts + 1] = body.output
    end
  end
  local function output_so_far()
    return table.concat(output_texts)
  end
  local function wait_event(name, timeout)
    local seen = false
    local key = 'event_' .. name
    dap.listeners.after[key]['nb_real_scenario'] = function()
      seen = true
    end
    local ok = vim.wait(timeout or 180000, function()
      return seen
    end, 100)
    dap.listeners.after[key]['nb_real_scenario'] = nil
    return ok
  end
  local function close_session()
    pcall(dap.close)
    vim.wait(15000, function()
      return dap.session() == nil
    end, 100)
  end

  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 120000)
  check_true('debug client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  local session = state.for_client(client.id)
  check_true('debug session state present', session ~= nil)
  if session then
    check('debug session uses socket transport', session.transport, 'socket')
    check('socket session index is isolated', session.index_mode, 'isolated')
    check_true('debug adapter port reported', type(session.debug_port) == 'number' and session.debug_port > 0)
  end
  check_true('java+ adapter registered', type(dap.adapters['java+']) == 'function')

  -- Debug run: breakpoint on the println line (line 7 of App.java) stops.
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 7, 0 })
  vim.fn.maparg('<F9>', 'n', false, true).callback()
  local stopped = false
  dap.listeners.after.event_stopped['nb_real_scenario'] = function()
    stopped = true
  end
  vim.fn.maparg('<F5>', 'n', false, true).callback()
  local stopped_ok = vim.wait(180000, function()
    return stopped
  end, 100)
  check_true('debug session stops at breakpoint', stopped_ok)
  local frame_line = nil
  local sess = dap.session()
  if sess then
    -- Focus the stopped thread so dap.continue() resumes directly
    -- instead of prompting interactively (headless has no TTY).
    for tid, thread in pairs(sess.threads or {}) do
      if thread.stopped then
        sess.stopped_thread_id = tid
      end
    end
    local ok_frame, frame = pcall(function()
      return sess:current_frame()
    end)
    if ok_frame and type(frame) == 'table' then
      frame_line = frame.line
    end
  end
  if frame_line == nil then
    frame_line = vim.api.nvim_win_get_cursor(0)[1]
  end
  check('stopped at breakpoint line', frame_line, 7)
  dap.continue()
  local terminated1 = wait_event('terminated', 180000)
  close_session()
  check_true('debug session terminated after continue', terminated1)
  check_true('debug output emitted Hello, world', output_so_far():find('Hello, world', 1, true) ~= nil)
  dap.listeners.after.event_stopped['nb_real_scenario'] = nil

  -- Run without debugging: the breakpoint must not stop the program.
  local stopped2 = false
  dap.listeners.after.event_stopped['nb_real_scenario'] = function()
    stopped2 = true
  end
  dap_int.run({ debug = false, main_class = 'demo.App', bufnr = buf, root = project_root })
  local terminated2 = wait_event('terminated', 180000)
  close_session()
  check_true('noDebug run terminated', terminated2)
  check('noDebug run did not stop at breakpoint', stopped2, false)
  dap.listeners.after.event_stopped['nb_real_scenario'] = nil

  -- Recompile proof: change the greeting source; the next launch must run
  -- the new bytecode, not the stale class from the first launch.
  -- (Run noDebug: the server-side breakpoint from phase 1 persists in
  -- the NetBeans session across launches, so a debug run would stop
  -- again; noDebug must not stop, as phase 2 proved.)
  dap.clear_breakpoints()
  local greeter_path = vim.fs.joinpath(project_root, 'src/main/java/demo/Greeter.java')
  local greeter_lines = vim.fn.readfile(greeter_path)
  for i, line in ipairs(greeter_lines) do
    greeter_lines[i] = line:gsub('Hello, ', 'Hola, ')
  end
  vim.fn.writefile(greeter_lines, greeter_path)
  dap_int.run({ debug = false, main_class = 'demo.App', bufnr = buf, root = project_root })
  local terminated3 = wait_event('terminated', 180000)
  close_session()
  check_true('recompiled run terminated', terminated3)
  check_true('relaunched output uses recompiled source', output_so_far():find('Hola, world', 1, true) ~= nil)

  -- SIGKILL the socket server process: the client must go away and the
  -- debug port must close (no orphaned writer).
  local live_session = state.for_client(client.id)
  check_true('session still present before kill', live_session ~= nil)
  local port = live_session and live_session.debug_port or nil
  if live_session and live_session.job_pid then
    -- Kill the process group (launcher + JVM child), as cleanup does.
    if not pcall(vim.uv.kill, -live_session.job_pid, 'sigkill') then
      pcall(vim.uv.kill, live_session.job_pid, 'sigkill')
    end
  end
  local gone = vim.wait(15000, function()
    return vim.lsp.get_client_by_id(client.id) == nil
  end, 100)
  check_true('client exits after server SIGKILL', gone)
  if type(port) == 'number' then
    local probe = vim.uv.new_tcp()
    local refused = false
    probe:connect('127.0.0.1', port, function(err)
      if err then
        refused = true
      end
      probe:close()
    end)
    vim.wait(5000, function()
      return refused
    end, 100)
    check_true('debug adapter process exited after SIGKILL', refused)
  end

  -- Restart (FileType activation starts a fresh socket client) and stop
  -- gracefully: clean shutdown also closes the debug port.
  vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
  local ready2, client2 = wait_indexed(project_root, 120000)
  check_true('socket client restarted after kill', ready2 and client2 ~= nil)
  local session2 = client2 and state.for_client(client2.id) or nil
  local port2 = session2 and session2.debug_port or nil
  check('restarted session uses socket transport', session2 and session2.transport, 'socket')
  check('restarted client stops cleanly', stop_clients(15000), true)
  if type(port2) == 'number' then
    local probe = vim.uv.new_tcp()
    local refused = false
    probe:connect('127.0.0.1', port2, function(err)
      if err then
        refused = true
      end
      probe:close()
    end)
    vim.wait(5000, function()
      return refused
    end, 100)
    check_true('debug adapter exited after graceful stop', refused)
  end
  dap.listeners.after.event_output['nb_real_scenario'] = nil
end

local function scenario_junit()
  local dap = require('dap')
  local dap_int = require('netbeans_lsp.integrations.dap')
  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 120000)
  check_true('junit client started and indexed', ready and client ~= nil)
  if not client then
    return
  end

  -- Plain test run through the build tool (surefire -Dtest=Class#method):
  -- exactly one selected test runs and passes.
  local surefire_done, surefire_ok, surefire_result = false, nil, nil
  dap_int.run({
    test = true,
    debug = false,
    test_class = 'demo.AppTest',
    test_method = 'greets',
    bufnr = buf,
    root = project_root,
    on_complete = function(ok, result)
      surefire_ok = ok
      surefire_result = result
      surefire_done = true
    end,
  })
  local surefire_finished = vim.wait(300000, function()
    return surefire_done
  end, 200)
  check_true('surefire single-test run completed', surefire_finished)
  check('surefire single-test run passed', surefire_ok, true)
  if type(surefire_result) == 'table' then
    local text = (surefire_result.stdout or '') .. (surefire_result.stderr or '')
    check_true('surefire ran exactly one test', text:find('Tests run: 1', 1, true) ~= nil)
  end

  -- Debug run: ConsoleLauncher debuggee spawned suspended on JDWP and
  -- attached through the NetBeans adapter; only the selected test runs.
  local terminated = false
  dap.listeners.after.event_terminated['nb_real_scenario'] = function()
    terminated = true
  end
  dap_int.run({
    test = true,
    debug = true,
    test_class = 'demo.AppTest',
    test_method = 'greets',
    bufnr = buf,
    root = project_root,
  })
  local done = vim.wait(180000, function()
    return terminated
  end, 100)
  check_true('junit debug session terminated', done)
  local output = dap_int.debuggee_output(project_root)
  check_true('selected test ran under debugger', output:find('GREET_TEST_RAN', 1, true) ~= nil)
  check('unselected test did not run under debugger', output:find('ANSWER_TEST_RAN', 1, true), nil)
  dap.listeners.after.event_terminated['nb_real_scenario'] = nil
  check_no_ide_metadata(project_root)
  check('junit client stops cleanly', stop_clients(10000), true)
end

local function scenario_refactor()
  local refactoring = require('netbeans_lsp.refactoring')
  -- Interactive prompts are answered programmatically (headless): pick
  -- member 1 in the quick pick, name the superclass BaseGreeter.
  refactoring._prompt = function(prompt, default)
    if prompt:find('Select members', 1, true) ~= nil then
      return '1'
    end
    if prompt:find('Select class name', 1, true) ~= nil then
      return 'BaseGreeter'
    end
    return default or ''
  end
  local java_file = vim.fs.joinpath(project_root, java_rel)
  local buf = open_java(java_file)
  local ready, client = wait_indexed(project_root, 120000)
  check_true('refactor client started and indexed', ready and client ~= nil)
  if not client then
    return
  end
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 4, 20 })
  local initiated = refactoring.extract_superclass({ bufnr = buf })
  check_true('extract superclass initiated', initiated)
  local base_file = vim.fs.joinpath(project_root, 'src/main/java/demo/BaseGreeter.java')
  local applied = vim.wait(90000, function()
    if vim.fn.filereadable(base_file) ~= 1 then
      return false
    end
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if line:find('extends BaseGreeter', 1, true) ~= nil then
        return true
      end
    end
    return false
  end, 200)
  check_true('extract superclass applied (file created + extends)', applied)
  -- applyEdit creates the file on disk and puts content in its buffer
  -- (unsaved until written, standard LSP client behavior).
  local base_buf = vim.fn.bufnr(base_file)
  check_true('superclass buffer opened by applyEdit', base_buf > 0)
  if base_buf > 0 then
    local base_text = table.concat(vim.api.nvim_buf_get_lines(base_buf, 0, -1, false), '\n')
    check_true('superclass buffer declares BaseGreeter', base_text:find('class BaseGreeter', 1, true) ~= nil)
    check_true('superclass buffer holds greet method', base_text:find('greet', 1, true) ~= nil)
  end
  check_no_ide_metadata(project_root)
  check('refactor client stops cleanly', stop_clients(10000), true)
end

if scenario == 'maven' then
  scenario_maven()
elseif scenario == 'gradle' then
  scenario_gradle()
elseif scenario == 'nested' then
  scenario_nested()
elseif scenario == 'warm1' then
  scenario_warm(true)
elseif scenario == 'warm2' then
  scenario_warm(false)
elseif scenario == 'lombok' then
  scenario_lombok()
elseif scenario == 'archive' then
  scenario_archive()
elseif scenario == 'debug' then
  scenario_debug()
elseif scenario == 'junit' then
  scenario_junit()
elseif scenario == 'refactor' then
  scenario_refactor()
else
  check('known scenario ' .. tostring(scenario), false, true)
end

stop_clients(5000)

if failures == 0 then
  io.stdout:write(('REAL %s PASS (%d checks)\n'):format(scenario, checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d real %s checks failed\n'):format(failures, checks, scenario))
  vim.cmd('cq!')
end
