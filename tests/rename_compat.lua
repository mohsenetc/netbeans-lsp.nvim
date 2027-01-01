--- Rename compatibility checks: runtime paths, legacy settings migration, and
--- actual `:checkhealth netbeans-lsp.nvim` discovery.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/rename_compat.lua

local failures = 0
local checks = 0

local function check(name, got, want)
  checks = checks + 1
  if got ~= want then
    failures = failures + 1
    io.stdout:write(('FAIL %s: got %s want %s\n'):format(name, vim.inspect(got), vim.inspect(want)))
  end
end

local function write_file(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

local function read_text(path)
  local fd = io.open(path, 'r')
  if not fd then
    return nil
  end
  local text = fd:read('*a')
  fd:close()
  return text
end

local function child_env(extra)
  local env = vim.fn.environ()
  env.HOME = vim.env.HOME
  env.JAVA_HOME = vim.env.JAVA_HOME
  env.XDG_DATA_HOME = vim.env.XDG_DATA_HOME
  env.XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME
  env.XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME
  env.NVIM_LOG_FILE = vim.env.NVIM_LOG_FILE
  for key, value in pairs(extra or {}) do
    env[key] = value
  end
  return env
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp
local this_file = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))
local repo_root = vim.fs.dirname(vim.fs.dirname(this_file))

local saved_env = {
  HOME = vim.env.HOME,
  JAVA_HOME = vim.env.JAVA_HOME,
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
}

local function use_env(name)
  local base = vim.fs.joinpath(tmp, name)
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(base, 'data')
  vim.env.XDG_CACHE_HOME = vim.fs.joinpath(base, 'cache')
  vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(base, 'config')
  return vim.fs.joinpath(vim.env.XDG_DATA_HOME, 'nvim')
end

local config = require('netbeans_lsp.config')
local state = require('netbeans_lsp.state')
local activation = require('netbeans_lsp.activation')
local legacy = require('netbeans_lsp.legacy')

local function run_child(name, lines, env_extra)
  local script = vim.fs.joinpath(tmp, name .. '.lua')
  local out = vim.fs.joinpath(tmp, name .. '.out')
  write_file(script, lines)
  local extra = { NB_TEST_OUT = out }
  for key, value in pairs(env_extra or {}) do
    extra[key] = value
  end
  local result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    script,
  }, {
    text = true,
    env = child_env(extra),
  }):wait()
  return result, read_text(out) or ''
end

-- Fresh state uses only the new runtime locations.
local fresh_data = use_env('fresh')
local fresh_prefs = config.preferences_path('full')
check(
  'fresh preferences path uses netbeans-lsp.nvim',
  fresh_prefs,
  vim.fs.joinpath(fresh_data, 'netbeans-lsp.nvim', 'setup-full.json')
)
check('fresh data base uses netbeans-lsp.nvim', state.data_base(), vim.fs.joinpath(fresh_data, 'netbeans-lsp.nvim'))
check(
  'fresh trust path uses netbeans-lsp.nvim',
  activation.trust_path(),
  vim.fs.joinpath(fresh_data, 'netbeans-lsp.nvim', 'trust.json')
)
check('fresh data has no legacy directory', vim.fn.isdirectory(vim.fs.joinpath(fresh_data, 'nb-lsp')), 0)
check('fresh data has no migration marker without legacy state', vim.fn.filereadable(legacy.marker_path()), 0)
check('fresh preferences file not created on lookup', vim.fn.filereadable(fresh_prefs), 0)
check(
  'fresh cache base uses netbeans-lsp.nvim',
  state.base(),
  vim.fs.joinpath(vim.env.XDG_CACHE_HOME, 'nvim', 'netbeans-lsp.nvim')
)
check('fresh cache base created', vim.fn.isdirectory(state.base()), 1)
check('fresh cache has no legacy directory', vim.fn.isdirectory(vim.fs.joinpath(vim.env.XDG_CACHE_HOME, 'nvim', 'nb-lsp')), 0)

-- Upgrade: legacy settings/metadata copy once when new destinations are absent.
local upgrade_data = use_env('upgrade')
local legacy_data = vim.fs.joinpath(upgrade_data, 'nb-lsp')
local new_data = vim.fs.joinpath(upgrade_data, 'netbeans-lsp.nvim')
local legacy_prefs = {
  ['maven.enabled'] = false,
  ['gradle.enabled'] = false,
  ['dap.enabled'] = false,
}
local trusted_project = vim.fs.joinpath(tmp, 'legacy-trusted-project')
vim.fn.mkdir(trusted_project, 'p')
write_file(vim.fs.joinpath(legacy_data, 'setup-full.json'), { vim.json.encode(legacy_prefs) })
write_file(vim.fs.joinpath(legacy_data, 'setup-core.json'), { vim.json.encode({ ['maven.enabled'] = true }) })
write_file(vim.fs.joinpath(legacy_data, 'trust.json'), {
  vim.json.encode({
    version = 1,
    projects = {
      [activation.canonical(trusted_project)] = { trusted = true, decided_at = 1 },
    },
  }),
})
local legacy_manifest = { version = 1, netbeans = { installed = {} }, jdks = {}, maven = {} }
write_file(vim.fs.joinpath(legacy_data, 'manifest.json'), { vim.json.encode(legacy_manifest) })
write_file(vim.fs.joinpath(legacy_data, 'downloads', 'leave-untouched'), { 'legacy' })

check(
  'upgrade preferences path uses new data dir',
  config.preferences_path('full'),
  vim.fs.joinpath(new_data, 'setup-full.json')
)
check(
  'upgrade preferences content copied',
  read_text(vim.fs.joinpath(new_data, 'setup-full.json')),
  read_text(vim.fs.joinpath(legacy_data, 'setup-full.json'))
)
check('upgrade legacy preferences preserved', vim.fn.filereadable(vim.fs.joinpath(legacy_data, 'setup-full.json')), 1)
check('upgrade core preferences migrated', vim.fn.filereadable(vim.fs.joinpath(new_data, 'setup-core.json')), 1)
check('upgrade trust migrated', vim.fn.filereadable(vim.fs.joinpath(new_data, 'trust.json')), 1)
check('upgrade manifest migrated', vim.fn.filereadable(vim.fs.joinpath(new_data, 'manifest.json')), 1)
check('upgrade legacy trust preserved', vim.fn.filereadable(vim.fs.joinpath(legacy_data, 'trust.json')), 1)
check('upgrade legacy directories not copied', vim.fn.isdirectory(vim.fs.joinpath(new_data, 'downloads')), 0)
check('upgrade migration marker created', vim.fn.filereadable(legacy.marker_path()), 1)
local upgraded_cfg = config.resolve_setup({ profile = 'full' })
check('upgrade migrated preferences applied', upgraded_cfg and upgraded_cfg.features.maven, false)
check('upgrade migrated trust applied', activation.get_decision(trusted_project), true)

-- Existing newer state always wins and legacy files stay untouched.
local newer_data_root = use_env('newer')
local newer_legacy = vim.fs.joinpath(newer_data_root, 'nb-lsp')
local newer_dest = vim.fs.joinpath(newer_data_root, 'netbeans-lsp.nvim')
write_file(vim.fs.joinpath(newer_legacy, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false, ['gradle.enabled'] = false }),
})
write_file(vim.fs.joinpath(newer_dest, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = true, ['gradle.enabled'] = true }),
})
write_file(vim.fs.joinpath(newer_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [activation.canonical(trusted_project)] = { trusted = false } } }),
})
write_file(vim.fs.joinpath(newer_dest, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [activation.canonical(trusted_project)] = { trusted = true } } }),
})
write_file(vim.fs.joinpath(newer_legacy, 'manifest.json'), { vim.json.encode({ marker = 'legacy' }) })
write_file(vim.fs.joinpath(newer_dest, 'manifest.json'), { vim.json.encode({ marker = 'newer' }) })
local newer_pref_path = config.preferences_path('full')
check('newer preferences path preserved', newer_pref_path, vim.fs.joinpath(newer_dest, 'setup-full.json'))
local newer_cfg = config.resolve_setup({ profile = 'full' })
check('newer preferences not overwritten', newer_cfg and newer_cfg.features.maven, true)
check('newer trust not overwritten', activation.get_decision(trusted_project), true)
check(
  'newer manifest not overwritten',
  read_text(vim.fs.joinpath(newer_dest, 'manifest.json')):find('"newer"', 1, true) ~= nil,
  true
)
check(
  'conflicting legacy preferences left intact',
  read_text(vim.fs.joinpath(newer_legacy, 'setup-full.json')):find('false', 1, true) ~= nil,
  true
)
check('newer-state migration marker created', vim.fn.filereadable(legacy.marker_path()), 1)

-- Lazy spec loading via dofile before the plugin is on runtimepath migrates too.
local dofile_data_root = use_env('dofile')
write_file(vim.fs.joinpath(dofile_data_root, 'nb-lsp', 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false, ['gradle.enabled'] = false }),
})
local dofile_script = vim.fs.joinpath(tmp, 'dofile_preferences.lua')
write_file(dofile_script, {
  'local config = dofile([[' .. vim.fs.joinpath(repo_root, 'lua', 'netbeans_lsp', 'config.lua') .. ']])',
  "local cfg = config.resolve_setup({ profile = 'full' })",
  "vim.fn.writefile({",
  "  'PATH=' .. config.preferences_path('full'),",
  "  'MAVEN=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  "}, os.getenv('NB_RENAME_OUT'))",
})
local dofile_out = vim.fs.joinpath(tmp, 'dofile_out.txt')
local dofile_result = vim.system({
  vim.v.progpath,
  '--headless',
  '-u',
  'NONE',
  '-l',
  dofile_script,
}, {
  text = true,
  env = child_env({ NB_RENAME_OUT = dofile_out }),
}):wait()
check('dofile config child exits cleanly', dofile_result.code, 0)
local dofile_text = read_text(dofile_out) or ''
check(
  'dofile config migrates preferences before runtimepath',
  dofile_text:find('PATH=' .. vim.fs.joinpath(dofile_data_root, 'netbeans-lsp.nvim', 'setup-full.json'), 1, true) ~= nil,
  true
)
check('dofile config applies migrated preferences', dofile_text:find('MAVEN=false', 1, true) ~= nil, true)
check(
  'dofile config legacy preferences preserved',
  vim.fn.filereadable(vim.fs.joinpath(dofile_data_root, 'nb-lsp', 'setup-full.json')),
  1
)
check('dofile config migration marker created', vim.fn.filereadable(legacy.marker_path()), 1)

-- One-time migration survives deletion/reset of migrated files across restart.
local reset_data_root = use_env('restart_reset')
local reset_legacy = vim.fs.joinpath(reset_data_root, 'nb-lsp')
local reset_new = vim.fs.joinpath(reset_data_root, 'netbeans-lsp.nvim')
local reset_project = vim.fs.joinpath(tmp, 'reset-project')
vim.fn.mkdir(reset_project, 'p')
local reset_project_key = activation.canonical(reset_project)
write_file(vim.fs.joinpath(reset_legacy, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false, ['gradle.enabled'] = false }),
})
write_file(vim.fs.joinpath(reset_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [reset_project_key] = { trusted = true, decided_at = 1 } } }),
})
write_file(vim.fs.joinpath(reset_legacy, 'manifest.json'), {
  vim.json.encode({ version = 1, netbeans = { installed = {} }, jdks = {}, maven = {}, marker = 'legacy' }),
})
local reset_p1_result, reset_p1_out = run_child('restart_reset_p1', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  'local prefs = config.preferences_path(\'full\')',
  'local trust = activation.trust_path()',
  'local manifest_path = manifest.path()',
  'local function exists(path) return vim.fn.filereadable(path) == 1 end',
  "local cfg = config.resolve_setup({ profile = 'full' })",
  'local migrated = {',
  "  'MIGRATED_PREFS=' .. tostring(exists(prefs)),",
  "  'MIGRATED_TRUST=' .. tostring(exists(trust)),",
  "  'MIGRATED_MANIFEST=' .. tostring(exists(manifest_path)),",
  "  'MIGRATED_MAVEN=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  '}',
  '-- Simulate an interactive reset writing a newer decision, then deletion.',
  "activation.save_trust({ projects = { [os.getenv('NB_RESET_PROJECT')] = { trusted = false, decided_at = 2 } } })",
  "local saved_false = activation.get_decision(os.getenv('NB_RESET_PROJECT')) == false",
  'os.remove(trust)',
  'os.remove(prefs)',
  'os.remove(manifest_path)',
  'local after = {',
  "  'SAVED_FALSE=' .. tostring(saved_false),",
  "  'MARKER_BEFORE_RESTART=' .. tostring(exists(legacy.marker_path())),",
  "  'PREF_GONE=' .. tostring(not exists(prefs)),",
  "  'TRUST_GONE=' .. tostring(not exists(trust)),",
  "  'MANIFEST_GONE=' .. tostring(not exists(manifest_path)),",
  '}',
  "vim.fn.writefile(vim.list_extend(migrated, after), os.getenv('NB_TEST_OUT'))",
}, { NB_RESET_PROJECT = reset_project_key })
check('restart reset phase 1 exits cleanly', reset_p1_result.code, 0)
check('restart reset migrated all files', reset_p1_out:find('MIGRATED_PREFS=true', 1, true) ~= nil and reset_p1_out:find('MIGRATED_TRUST=true', 1, true) ~= nil and reset_p1_out:find('MIGRATED_MANIFEST=true', 1, true) ~= nil, true)
check('restart reset migrated prefs applied', reset_p1_out:find('MIGRATED_MAVEN=false', 1, true) ~= nil, true)
check('restart reset newer trust saved', reset_p1_out:find('SAVED_FALSE=true', 1, true) ~= nil, true)
check('restart reset marker existed before deletion', reset_p1_out:find('MARKER_BEFORE_RESTART=true', 1, true) ~= nil, true)
check('restart reset deleted migrated files', reset_p1_out:find('PREF_GONE=true', 1, true) ~= nil and reset_p1_out:find('TRUST_GONE=true', 1, true) ~= nil and reset_p1_out:find('MANIFEST_GONE=true', 1, true) ~= nil, true)

local reset_p2_result, reset_p2_out = run_child('restart_reset_p2', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  "local scans = 0",
  "local uv = vim.uv or vim.loop",
  'local original_scandir = uv.fs_scandir',
  "local legacy_dir = vim.fs.joinpath(vim.fn.stdpath('data'), 'nb-lsp')",
  'uv.fs_scandir = function(path, ...)',
  '  if path == legacy_dir then scans = scans + 1 end',
  '  return original_scandir(path, ...)',
  'end',
  'local data = state.data_base()',
  'uv.fs_scandir = original_scandir',
  "local cfg = config.resolve_setup({ profile = 'full' })",
  "local md, md_err = manifest.load()",
  "local out = {",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_RESET_PROJECT'))),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(config.preferences_path('full')) == 1),",
  "  'DEFAULT_MAVEN=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  "  'MANIFEST_EXISTS=' .. tostring(vim.fn.filereadable(manifest.path()) == 1),",
  "  'MANIFEST_EMPTY=' .. tostring(md ~= nil and md.netbeans and next(md.netbeans.installed or {}) == nil),",
  "  'LEGACY_TRUST_PRESERVED=' .. tostring(vim.fn.filereadable(vim.fs.joinpath(os.getenv('NB_LEGACY_DATA'), 'trust.json')) == 1),",
  "  'MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'SCANS=' .. tostring(scans),",
  '}',
  "vim.fn.writefile(out, os.getenv('NB_TEST_OUT'))",
}, { NB_RESET_PROJECT = reset_project_key, NB_LEGACY_DATA = reset_legacy })
check('restart reset phase 2 exits cleanly', reset_p2_result.code, 0)
check('restart reset trust decision stays unset', reset_p2_out:find('DECISION=nil', 1, true) ~= nil, true)
check('restart reset prefs stay deleted', reset_p2_out:find('PREFS_EXISTS=false', 1, true) ~= nil, true)
check('restart reset default prefs apply', reset_p2_out:find('DEFAULT_MAVEN=true', 1, true) ~= nil, true)
check('restart reset manifest stays deleted', reset_p2_out:find('MANIFEST_EXISTS=false', 1, true) ~= nil, true)
check('restart reset manifest loads empty', reset_p2_out:find('MANIFEST_EMPTY=true', 1, true) ~= nil, true)
check('restart reset legacy remains untouched', reset_p2_out:find('LEGACY_TRUST_PRESERVED=true', 1, true) ~= nil, true)
check('restart reset durable marker persists', reset_p2_out:find('MARKER=true', 1, true) ~= nil, true)
check('restart reset does not rescan legacy', reset_p2_out:find('SCANS=0', 1, true) ~= nil, true)
check('restart reset no new prefs recreated', vim.fn.filereadable(vim.fs.joinpath(reset_new, 'setup-full.json')), 0)
check('restart reset no new trust recreated', vim.fn.filereadable(vim.fs.joinpath(reset_new, 'trust.json')), 0)
check('restart reset no new manifest recreated', vim.fn.filereadable(vim.fs.joinpath(reset_new, 'manifest.json')), 0)

-- Pre-existing newer files win, still mark migration complete, and deleted
-- newer files are not restored from legacy after restart.
local pre_data_root = use_env('restart_preexisting')
local pre_legacy = vim.fs.joinpath(pre_data_root, 'nb-lsp')
local pre_new = vim.fs.joinpath(pre_data_root, 'netbeans-lsp.nvim')
local pre_project = vim.fs.joinpath(tmp, 'preexisting-project')
vim.fn.mkdir(pre_project, 'p')
local pre_project_key = activation.canonical(pre_project)
write_file(vim.fs.joinpath(pre_legacy, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false, ['gradle.enabled'] = false }),
})
write_file(vim.fs.joinpath(pre_new, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = true, ['gradle.enabled'] = true }),
})
write_file(vim.fs.joinpath(pre_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [pre_project_key] = { trusted = true, decided_at = 1 } } }),
})
write_file(vim.fs.joinpath(pre_new, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [pre_project_key] = { trusted = false, decided_at = 2 } } }),
})
write_file(vim.fs.joinpath(pre_legacy, 'manifest.json'), {
  vim.json.encode({ version = 1, netbeans = { installed = {} }, jdks = {}, maven = {}, marker = 'legacy' }),
})
write_file(vim.fs.joinpath(pre_new, 'manifest.json'), {
  vim.json.encode({ version = 1, netbeans = { installed = {} }, jdks = {}, maven = {}, marker = 'newer' }),
})
local pre_p1_result, pre_p1_out = run_child('restart_pre_p1', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  "local data = state.data_base()",
  "local cfg = config.resolve_setup({ profile = 'full' })",
  "local decision = activation.get_decision(os.getenv('NB_PRE_PROJECT'))",
  "local manifest_text = table.concat(vim.fn.readfile(manifest.path()), '\\n')",
  "local marker = vim.fn.filereadable(legacy.marker_path()) == 1",
  "local prefs = config.preferences_path('full')",
  "local trust = activation.trust_path()",
  "local manifest_path = manifest.path()",
  'os.remove(prefs)',
  'os.remove(trust)',
  'os.remove(manifest_path)',
  "vim.fn.writefile({",
  "  'PREFS_NEWER=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  "  'TRUST_NEWER=' .. tostring(decision),",
  "  'MANIFEST_NEWER=' .. tostring(manifest_text:find('\"newer\"', 1, true) ~= nil),",
  "  'MARKER=' .. tostring(marker),",
  "  'DELETED_AFTER_MIGRATION=' .. tostring(vim.fn.filereadable(prefs) == 0 and vim.fn.filereadable(trust) == 0 and vim.fn.filereadable(manifest_path) == 0),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PRE_PROJECT = pre_project_key })
check('preexisting phase 1 exits cleanly', pre_p1_result.code, 0)
check('preexisting newer prefs preserved', pre_p1_out:find('PREFS_NEWER=true', 1, true) ~= nil, true)
check('preexisting newer trust preserved', pre_p1_out:find('TRUST_NEWER=false', 1, true) ~= nil, true)
check('preexisting newer manifest preserved', pre_p1_out:find('MANIFEST_NEWER=true', 1, true) ~= nil, true)
check('preexisting migration marker created despite no copies', pre_p1_out:find('MARKER=true', 1, true) ~= nil, true)
check('preexisting newer files deleted after migration', pre_p1_out:find('DELETED_AFTER_MIGRATION=true', 1, true) ~= nil, true)

local pre_p2_result, pre_p2_out = run_child('restart_pre_p2', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  "local data = state.data_base()",
  "local cfg = config.resolve_setup({ profile = 'full' })",
  "local md = manifest.load()",
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_PRE_PROJECT'))),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(config.preferences_path('full')) == 1),",
  "  'DEFAULT_MAVEN=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  "  'MANIFEST_EXISTS=' .. tostring(vim.fn.filereadable(manifest.path()) == 1),",
  "  'MANIFEST_EMPTY=' .. tostring(md ~= nil and md.netbeans and next(md.netbeans.installed or {}) == nil),",
  "  'MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'LEGACY_PREFS_PRESERVED=' .. tostring(vim.fn.filereadable(vim.fs.joinpath(os.getenv('NB_LEGACY_DATA'), 'setup-full.json')) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PRE_PROJECT = pre_project_key, NB_LEGACY_DATA = pre_legacy })
check('preexisting phase 2 exits cleanly', pre_p2_result.code, 0)
check('preexisting reset trust stays unset', pre_p2_out:find('DECISION=nil', 1, true) ~= nil, true)
check('preexisting reset prefs stay deleted', pre_p2_out:find('PREFS_EXISTS=false', 1, true) ~= nil, true)
check('preexisting reset default prefs apply', pre_p2_out:find('DEFAULT_MAVEN=true', 1, true) ~= nil, true)
check('preexisting reset manifest stays deleted', pre_p2_out:find('MANIFEST_EXISTS=false', 1, true) ~= nil, true)
check('preexisting reset manifest loads empty', pre_p2_out:find('MANIFEST_EMPTY=true', 1, true) ~= nil, true)
check('preexisting reset marker persists', pre_p2_out:find('MARKER=true', 1, true) ~= nil, true)
check('preexisting reset legacy prefs preserved', pre_p2_out:find('LEGACY_PREFS_PRESERVED=true', 1, true) ~= nil, true)

-- An unrelated unreadable legacy manifest must not make completed files
-- re-importable; only the failed manifest retries after recovery.
local partial_root = use_env('partial_manifest')
local partial_legacy = vim.fs.joinpath(partial_root, 'nb-lsp')
local partial_new = vim.fs.joinpath(partial_root, 'netbeans-lsp.nvim')
local partial_project = vim.fs.joinpath(tmp, 'partial-project')
vim.fn.mkdir(partial_project, 'p')
local partial_project_key = activation.canonical(partial_project)
write_file(vim.fs.joinpath(partial_legacy, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false, ['gradle.enabled'] = false }),
})
write_file(vim.fs.joinpath(partial_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [partial_project_key] = { trusted = true, decided_at = 1 } } }),
})
local partial_manifest = vim.fs.joinpath(partial_legacy, 'manifest.json')
write_file(partial_manifest, {
  vim.json.encode({ version = 1, netbeans = { installed = {} }, jdks = {}, maven = {}, marker = 'legacy' }),
})
vim.fn.setfperm(partial_manifest, '---------')
check('unreadable manifest fixture is unreadable', vim.fn.filereadable(partial_manifest), 0)

local partial_p1_result, partial_p1_out = run_child('partial_manifest_p1', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "local prefs = config.preferences_path('full')",
  'local trust = activation.trust_path()',
  'local manifest_path = manifest.path()',
  "local project = os.getenv('NB_PARTIAL_PROJECT')",
  'local trust_initial = activation.get_decision(project)',
  'activation.save_trust({ projects = { [project] = { trusted = false, decided_at = 2 } } })',
  'local saved_false = activation.get_decision(project) == false',
  'os.remove(trust)',
  'os.remove(prefs)',
  "local function marker(name) return vim.fn.filereadable(legacy.file_marker_path(nil, name)) == 1 end",
  "vim.fn.writefile({",
  "  'TRUST_INITIAL=' .. tostring(trust_initial),",
  "  'SAVED_FALSE=' .. tostring(saved_false),",
  "  'TRUST_MARKER=' .. tostring(marker('trust.json')),",
  "  'PREFS_MARKER=' .. tostring(marker('setup-full.json')),",
  "  'MANIFEST_MARKER=' .. tostring(marker('manifest.json')),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'MANIFEST_ABSENT=' .. tostring(vim.fn.filereadable(manifest_path) == 0),",
  "  'TRUST_GONE=' .. tostring(vim.fn.filereadable(trust) == 0),",
  "  'PREFS_GONE=' .. tostring(vim.fn.filereadable(prefs) == 0),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PARTIAL_PROJECT = partial_project_key })
check('partial manifest phase 1 exits cleanly', partial_p1_result.code, 0)
check('partial manifest trust migrated initially', partial_p1_out:find('TRUST_INITIAL=true', 1, true) ~= nil, true)
check('partial manifest reset trust saved', partial_p1_out:find('SAVED_FALSE=true', 1, true) ~= nil, true)
check('partial manifest trust completion durable', partial_p1_out:find('TRUST_MARKER=true', 1, true) ~= nil, true)
check('partial manifest prefs completion durable', partial_p1_out:find('PREFS_MARKER=true', 1, true) ~= nil, true)
check('partial manifest failed file lacks completion', partial_p1_out:find('MANIFEST_MARKER=false', 1, true) ~= nil, true)
check('partial manifest global marker withheld', partial_p1_out:find('GLOBAL_MARKER=false', 1, true) ~= nil, true)
check('partial manifest failed file not created', partial_p1_out:find('MANIFEST_ABSENT=true', 1, true) ~= nil, true)
check('partial manifest deleted completed trust', partial_p1_out:find('TRUST_GONE=true', 1, true) ~= nil, true)
check('partial manifest deleted completed prefs', partial_p1_out:find('PREFS_GONE=true', 1, true) ~= nil, true)

local partial_p2_result, partial_p2_out = run_child('partial_manifest_p2', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "local cfg = config.resolve_setup({ profile = 'full' })",
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_PARTIAL_PROJECT'))),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(config.preferences_path('full')) == 1),",
  "  'DEFAULT_MAVEN=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  "  'MANIFEST_ABSENT=' .. tostring(vim.fn.filereadable(manifest.path()) == 0),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'LEGACY_TRUST=' .. tostring(vim.fn.filereadable(vim.fs.joinpath(os.getenv('NB_LEGACY_DATA'), 'trust.json')) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PARTIAL_PROJECT = partial_project_key, NB_LEGACY_DATA = partial_legacy })
check('partial manifest phase 2 exits cleanly', partial_p2_result.code, 0)
check('partial manifest restart trust stays unset', partial_p2_out:find('DECISION=nil', 1, true) ~= nil, true)
check('partial manifest restart prefs stay deleted', partial_p2_out:find('PREFS_EXISTS=false', 1, true) ~= nil, true)
check('partial manifest restart default prefs apply', partial_p2_out:find('DEFAULT_MAVEN=true', 1, true) ~= nil, true)
check('partial manifest restart manifest still absent', partial_p2_out:find('MANIFEST_ABSENT=true', 1, true) ~= nil, true)
check('partial manifest restart global marker withheld', partial_p2_out:find('GLOBAL_MARKER=false', 1, true) ~= nil, true)
check('partial manifest restart legacy preserved', partial_p2_out:find('LEGACY_TRUST=true', 1, true) ~= nil, true)

vim.fn.setfperm(partial_manifest, 'rw-r--r--')
check('recovered manifest fixture readable', vim.fn.filereadable(partial_manifest), 1)
local partial_p3_result, partial_p3_out = run_child('partial_manifest_p3', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "local prefs = config.preferences_path('full')",
  'local manifest_path = manifest.path()',
  "local manifest_text = vim.fn.filereadable(manifest_path) == 1 and table.concat(vim.fn.readfile(manifest_path), '\\n') or ''",
  "local function marker(name) return vim.fn.filereadable(legacy.file_marker_path(nil, name)) == 1 end",
  'os.remove(manifest_path)',
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_PARTIAL_PROJECT'))),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(prefs) == 1),",
  "  'MANIFEST_RECOVERED=' .. tostring(manifest_text:find('legacy', 1, true) ~= nil),",
  "  'TRUST_MARKER=' .. tostring(marker('trust.json')),",
  "  'PREFS_MARKER=' .. tostring(marker('setup-full.json')),",
  "  'MANIFEST_MARKER=' .. tostring(marker('manifest.json')),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'MANIFEST_DELETED=' .. tostring(vim.fn.filereadable(manifest_path) == 0),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PARTIAL_PROJECT = partial_project_key })
check('partial manifest recovery exits cleanly', partial_p3_result.code, 0)
check('partial manifest recovery trust stays unset', partial_p3_out:find('DECISION=nil', 1, true) ~= nil, true)
check('partial manifest recovery prefs stay deleted', partial_p3_out:find('PREFS_EXISTS=false', 1, true) ~= nil, true)
check('partial manifest recovery retries failed file', partial_p3_out:find('MANIFEST_RECOVERED=true', 1, true) ~= nil, true)
check('partial manifest recovery all file markers', partial_p3_out:find('TRUST_MARKER=true', 1, true) ~= nil and partial_p3_out:find('PREFS_MARKER=true', 1, true) ~= nil and partial_p3_out:find('MANIFEST_MARKER=true', 1, true) ~= nil, true)
check('partial manifest recovery completes global marker', partial_p3_out:find('GLOBAL_MARKER=true', 1, true) ~= nil, true)
check('partial manifest recovery deletes recovered file', partial_p3_out:find('MANIFEST_DELETED=true', 1, true) ~= nil, true)

local partial_p4_result, partial_p4_out = run_child('partial_manifest_p4', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local config = require('netbeans_lsp.config')",
  "local manifest = require('netbeans_lsp.manifest')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_PARTIAL_PROJECT'))),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(config.preferences_path('full')) == 1),",
  "  'MANIFEST_EXISTS=' .. tostring(vim.fn.filereadable(manifest.path()) == 1),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PARTIAL_PROJECT = partial_project_key })
check('partial manifest phase 4 exits cleanly', partial_p4_result.code, 0)
check('partial manifest phase 4 trust stays unset', partial_p4_out:find('DECISION=nil', 1, true) ~= nil, true)
check('partial manifest phase 4 prefs stay deleted', partial_p4_out:find('PREFS_EXISTS=false', 1, true) ~= nil, true)
check('partial manifest phase 4 manifest stays deleted', partial_p4_out:find('MANIFEST_EXISTS=false', 1, true) ~= nil, true)
check('partial manifest phase 4 global marker persists', partial_p4_out:find('GLOBAL_MARKER=true', 1, true) ~= nil, true)

-- Pre-existing newer files stay protected when another legacy file fails.
local partial_newer_root = use_env('partial_preexisting')
local partial_newer_legacy = vim.fs.joinpath(partial_newer_root, 'nb-lsp')
local partial_newer_dest = vim.fs.joinpath(partial_newer_root, 'netbeans-lsp.nvim')
local partial_newer_project = vim.fs.joinpath(tmp, 'partial-newer-project')
vim.fn.mkdir(partial_newer_project, 'p')
local partial_newer_key = activation.canonical(partial_newer_project)
write_file(vim.fs.joinpath(partial_newer_legacy, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false }),
})
write_file(vim.fs.joinpath(partial_newer_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [partial_newer_key] = { trusted = true, decided_at = 1 } } }),
})
local partial_newer_manifest = vim.fs.joinpath(partial_newer_legacy, 'manifest.json')
write_file(partial_newer_manifest, {
  vim.json.encode({ version = 1, netbeans = { installed = {} }, jdks = {}, maven = {}, marker = 'legacy' }),
})
vim.fn.setfperm(partial_newer_manifest, '---------')
write_file(vim.fs.joinpath(partial_newer_dest, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = true }),
})
write_file(vim.fs.joinpath(partial_newer_dest, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [partial_newer_key] = { trusted = false, decided_at = 2 } } }),
})
local partial_newer_p1_result, partial_newer_p1_out = run_child('partial_newer_p1', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local legacy = require('netbeans_lsp.legacy')",
  "local manifest = require('netbeans_lsp.manifest')",
  'local data = state.data_base()',
  "local cfg = config.resolve_setup({ profile = 'full' })",
  "local project = os.getenv('NB_PARTIAL_NEWER_PROJECT')",
  'local trust_before = activation.get_decision(project)',
  'local prefs = config.preferences_path(\'full\')',
  'local trust = activation.trust_path()',
  'local manifest_path = manifest.path()',
  'os.remove(prefs)',
  'os.remove(trust)',
  "local function marker(name) return vim.fn.filereadable(legacy.file_marker_path(nil, name)) == 1 end",
  "vim.fn.writefile({",
  "  'TRUST_NEWER=' .. tostring(trust_before),",
  "  'PREFS_NEWER=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  "  'TRUST_MARKER=' .. tostring(marker('trust.json')),",
  "  'PREFS_MARKER=' .. tostring(marker('setup-full.json')),",
  "  'MANIFEST_MARKER=' .. tostring(marker('manifest.json')),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'MANIFEST_ABSENT=' .. tostring(vim.fn.filereadable(manifest_path) == 0),",
  "  'TRUST_GONE=' .. tostring(vim.fn.filereadable(trust) == 0),",
  "  'PREFS_GONE=' .. tostring(vim.fn.filereadable(prefs) == 0),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PARTIAL_NEWER_PROJECT = partial_newer_key })
check('partial newer phase 1 exits cleanly', partial_newer_p1_result.code, 0)
check('partial newer preexisting trust won', partial_newer_p1_out:find('TRUST_NEWER=false', 1, true) ~= nil, true)
check('partial newer preexisting prefs won', partial_newer_p1_out:find('PREFS_NEWER=true', 1, true) ~= nil, true)
check('partial newer preexisting trust marked done', partial_newer_p1_out:find('TRUST_MARKER=true', 1, true) ~= nil, true)
check('partial newer preexisting prefs marked done', partial_newer_p1_out:find('PREFS_MARKER=true', 1, true) ~= nil, true)
check('partial newer failed manifest not marked', partial_newer_p1_out:find('MANIFEST_MARKER=false', 1, true) ~= nil, true)
check('partial newer global marker withheld', partial_newer_p1_out:find('GLOBAL_MARKER=false', 1, true) ~= nil, true)
check('partial newer deleted preexisting files', partial_newer_p1_out:find('TRUST_GONE=true', 1, true) ~= nil and partial_newer_p1_out:find('PREFS_GONE=true', 1, true) ~= nil, true)

local partial_newer_p2_result, partial_newer_p2_out = run_child('partial_newer_p2', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local config = require('netbeans_lsp.config')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "local cfg = config.resolve_setup({ profile = 'full' })",
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_PARTIAL_NEWER_PROJECT'))),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(config.preferences_path('full')) == 1),",
  "  'DEFAULT_MAVEN=' .. tostring(cfg and cfg.features and cfg.features.maven),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_PARTIAL_NEWER_PROJECT = partial_newer_key })
check('partial newer phase 2 exits cleanly', partial_newer_p2_result.code, 0)
check('partial newer restart trust not reimported', partial_newer_p2_out:find('DECISION=nil', 1, true) ~= nil, true)
check('partial newer restart prefs not reimported', partial_newer_p2_out:find('PREFS_EXISTS=false', 1, true) ~= nil, true)
check('partial newer restart default prefs apply', partial_newer_p2_out:find('DEFAULT_MAVEN=true', 1, true) ~= nil, true)
check('partial newer restart global marker withheld', partial_newer_p2_out:find('GLOBAL_MARKER=false', 1, true) ~= nil, true)
vim.fn.setfperm(partial_newer_manifest, 'rw-r--r--')

-- Unreadable legacy trust fails closed, then retries after recovery and does
-- not restore stale trust after deletion.
local fail_closed_root = use_env('trust_fail_closed')
local fail_closed_legacy = vim.fs.joinpath(fail_closed_root, 'nb-lsp')
local fail_closed_project = vim.fs.joinpath(tmp, 'fail-closed-project')
vim.fn.mkdir(fail_closed_project, 'p')
local fail_closed_key = activation.canonical(fail_closed_project)
write_file(vim.fs.joinpath(fail_closed_legacy, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false }),
})
local fail_closed_trust = vim.fs.joinpath(fail_closed_legacy, 'trust.json')
write_file(fail_closed_trust, {
  vim.json.encode({ version = 1, projects = { [fail_closed_key] = { trusted = true, decided_at = 1 } } }),
})
vim.fn.setfperm(fail_closed_trust, '---------')
check('unreadable trust fixture is unreadable', vim.fn.filereadable(fail_closed_trust), 0)
local fail_closed_p1_result, fail_closed_p1_out = run_child('fail_closed_p1', {
  "local config = require('netbeans_lsp.config')",
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "local function marker(name) return vim.fn.filereadable(legacy.file_marker_path(nil, name)) == 1 end",
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_FAIL_CLOSED_PROJECT'))),",
  "  'TRUST_EXISTS=' .. tostring(vim.fn.filereadable(activation.trust_path()) == 1),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(config.preferences_path('full')) == 1),",
  "  'TRUST_MARKER=' .. tostring(marker('trust.json')),",
  "  'PREFS_MARKER=' .. tostring(marker('setup-full.json')),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_FAIL_CLOSED_PROJECT = fail_closed_key })
check('fail closed trust phase 1 exits cleanly', fail_closed_p1_result.code, 0)
check('fail closed unreadable trust stays unset', fail_closed_p1_out:find('DECISION=nil', 1, true) ~= nil, true)
check('fail closed unreadable trust not copied', fail_closed_p1_out:find('TRUST_EXISTS=false', 1, true) ~= nil, true)
check('fail closed unrelated prefs migrated', fail_closed_p1_out:find('PREFS_EXISTS=true', 1, true) ~= nil, true)
check('fail closed trust lacks marker', fail_closed_p1_out:find('TRUST_MARKER=false', 1, true) ~= nil, true)
check('fail closed prefs marker recorded', fail_closed_p1_out:find('PREFS_MARKER=true', 1, true) ~= nil, true)
check('fail closed global marker withheld', fail_closed_p1_out:find('GLOBAL_MARKER=false', 1, true) ~= nil, true)

vim.fn.setfperm(fail_closed_trust, 'rw-r--r--')
local fail_closed_p2_result, fail_closed_p2_out = run_child('fail_closed_p2', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local config = require('netbeans_lsp.config')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "local project = os.getenv('NB_FAIL_CLOSED_PROJECT')",
  'local prefs = config.preferences_path(\'full\')',
  'local trust = activation.trust_path()',
  'local recovered_true = activation.get_decision(project)',
  'activation.save_trust({ projects = { [project] = { trusted = false, decided_at = 3 } } })',
  'os.remove(trust)',
  'os.remove(prefs)',
  "vim.fn.writefile({",
  "  'RECOVERED=' .. tostring(recovered_true),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'TRUST_MARKER=' .. tostring(vim.fn.filereadable(legacy.file_marker_path(nil, 'trust.json')) == 1),",
  "  'TRUST_GONE=' .. tostring(vim.fn.filereadable(trust) == 0),",
  "  'PREFS_GONE=' .. tostring(vim.fn.filereadable(prefs) == 0),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_FAIL_CLOSED_PROJECT = fail_closed_key })
check('fail closed trust recovery exits cleanly', fail_closed_p2_result.code, 0)
check('fail closed trust retries after recovery', fail_closed_p2_out:find('RECOVERED=true', 1, true) ~= nil, true)
check('fail closed trust recovery completes marker', fail_closed_p2_out:find('GLOBAL_MARKER=true', 1, true) ~= nil, true)
check('fail closed trust recovery marks file done', fail_closed_p2_out:find('TRUST_MARKER=true', 1, true) ~= nil, true)
check('fail closed trust deleted after migration', fail_closed_p2_out:find('TRUST_GONE=true', 1, true) ~= nil and fail_closed_p2_out:find('PREFS_GONE=true', 1, true) ~= nil, true)
local fail_closed_p3_result, fail_closed_p3_out = run_child('fail_closed_p3', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local config = require('netbeans_lsp.config')",
  'local data = state.data_base()',
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_FAIL_CLOSED_PROJECT'))),",
  "  'PREFS_EXISTS=' .. tostring(vim.fn.filereadable(config.preferences_path('full')) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_FAIL_CLOSED_PROJECT = fail_closed_key })
check('fail closed trust phase 3 exits cleanly', fail_closed_p3_result.code, 0)
check('fail closed trust restart stays unset', fail_closed_p3_out:find('DECISION=nil', 1, true) ~= nil, true)
check('fail closed prefs restart stay deleted', fail_closed_p3_out:find('PREFS_EXISTS=false', 1, true) ~= nil, true)

-- Deterministic marker-publication fault: no concurrent newer trust fails
-- closed, cleans only private temp files, and retries successfully later.
local marker_fault_root = use_env('marker_fault_plain')
local marker_fault_legacy = vim.fs.joinpath(marker_fault_root, 'nb-lsp')
local marker_fault_project = vim.fs.joinpath(tmp, 'marker-fault-project')
vim.fn.mkdir(marker_fault_project, 'p')
local marker_fault_key = activation.canonical(marker_fault_project)
write_file(vim.fs.joinpath(marker_fault_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [marker_fault_key] = { trusted = true, decided_at = 1 } } }),
})
local marker_fault_p1_result, marker_fault_p1_out = run_child('marker_fault_plain_p1', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local legacy = require('netbeans_lsp.legacy')",
  "local uv = vim.uv or vim.loop",
  "local marker = legacy.file_marker_path(nil, 'trust.json')",
  'local original_link = uv.fs_link',
  'uv.fs_link = function(src, dst, ...)',
  '  if dst == marker then',
  "    return nil, 'EIO'",
  '  end',
  '  return original_link(src, dst, ...)',
  'end',
  'local data = state.data_base()',
  "local new_root = vim.fs.joinpath(vim.fn.stdpath('data'), 'netbeans-lsp.nvim')",
  "local marker_dir = vim.fs.dirname(legacy.file_marker_path(nil, 'trust.json'))",
  "local leftovers = #vim.fn.globpath(new_root, '*legacy-tmp-*', false, true) + #vim.fn.globpath(marker_dir, '*legacy-tmp-*', false, true)",
  "local out = {",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_MARKER_FAULT_PROJECT'))),",
  "  'TRUST_EXISTS=' .. tostring(vim.fn.filereadable(activation.trust_path()) == 1),",
  "  'TRUST_MARKER=' .. tostring(vim.fn.filereadable(marker) == 1),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'TEMP_LEFTOVERS=' .. tostring(leftovers),",
  '}',
  'uv.fs_link = original_link',
  "vim.fn.writefile(out, os.getenv('NB_TEST_OUT'))",
}, { NB_MARKER_FAULT_PROJECT = marker_fault_key })
check('marker fault plain phase 1 exits cleanly', marker_fault_p1_result.code, 0)
check('marker fault plain trust fails closed', marker_fault_p1_out:find('DECISION=nil', 1, true) ~= nil, true)
check('marker fault plain trust file absent', marker_fault_p1_out:find('TRUST_EXISTS=false', 1, true) ~= nil, true)
check('marker fault plain trust marker absent', marker_fault_p1_out:find('TRUST_MARKER=false', 1, true) ~= nil, true)
check('marker fault plain global marker withheld', marker_fault_p1_out:find('GLOBAL_MARKER=false', 1, true) ~= nil, true)
check('marker fault plain removes private temp files', marker_fault_p1_out:find('TEMP_LEFTOVERS=0', 1, true) ~= nil, true)

local marker_fault_p2_result, marker_fault_p2_out = run_child('marker_fault_plain_p2', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_MARKER_FAULT_PROJECT'))),",
  "  'TRUST_MARKER=' .. tostring(vim.fn.filereadable(legacy.file_marker_path(nil, 'trust.json')) == 1),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_MARKER_FAULT_PROJECT = marker_fault_key })
check('marker fault plain retry exits cleanly', marker_fault_p2_result.code, 0)
check('marker fault plain retry migrates trust', marker_fault_p2_out:find('DECISION=true', 1, true) ~= nil, true)
check('marker fault plain retry marks file done', marker_fault_p2_out:find('TRUST_MARKER=true', 1, true) ~= nil, true)
check('marker fault plain retry completes globally', marker_fault_p2_out:find('GLOBAL_MARKER=true', 1, true) ~= nil, true)

-- Deterministic marker-publication fault with a concurrently renamed newer
-- decision: rollback must not unlink the shared destination.
local marker_race_root = use_env('marker_fault_race')
local marker_race_legacy = vim.fs.joinpath(marker_race_root, 'nb-lsp')
local marker_race_dest = vim.fs.joinpath(marker_race_root, 'netbeans-lsp.nvim', 'trust.json')
local marker_race_src = vim.fs.joinpath(marker_race_root, 'newer-trust.json')
local marker_race_project = vim.fs.joinpath(tmp, 'marker-race-project')
vim.fn.mkdir(marker_race_project, 'p')
local marker_race_key = activation.canonical(marker_race_project)
write_file(vim.fs.joinpath(marker_race_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = { [marker_race_key] = { trusted = true, decided_at = 1 } } }),
})
write_file(marker_race_src, {
  vim.json.encode({ version = 1, projects = { [marker_race_key] = { trusted = false, decided_at = 2 } } }),
})
local marker_race_p1_result, marker_race_p1_out = run_child('marker_fault_race_p1', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local legacy = require('netbeans_lsp.legacy')",
  "local uv = vim.uv or vim.loop",
  "local marker = legacy.file_marker_path(nil, 'trust.json')",
  'local original_link = uv.fs_link',
  'local hook_called = false',
  'uv.fs_link = function(src, dst, ...)',
  '  if dst == marker then',
  '    if not hook_called then',
  '      hook_called = true',
  "      local renamed = uv.fs_rename(os.getenv('NB_NEW_TRUST_SRC'), os.getenv('NB_NEW_TRUST_DEST'))",
  "      if not renamed then return nil, 'rename failed' end",
  '    end',
  "    return nil, 'EIO'",
  '  end',
  '  return original_link(src, dst, ...)',
  'end',
  'local data = state.data_base()',
  "local new_root = vim.fs.joinpath(vim.fn.stdpath('data'), 'netbeans-lsp.nvim')",
  "local marker_dir = vim.fs.dirname(marker)",
  "local leftovers = #vim.fn.globpath(new_root, '*legacy-tmp-*', false, true) + #vim.fn.globpath(marker_dir, '*legacy-tmp-*', false, true)",
  "local out = {",
  "  'HOOK=' .. tostring(hook_called),",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_MARKER_RACE_PROJECT'))),",
  "  'TRUST_EXISTS=' .. tostring(vim.fn.filereadable(os.getenv('NB_NEW_TRUST_DEST')) == 1),",
  "  'TRUST_MARKER=' .. tostring(vim.fn.filereadable(marker) == 1),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "  'TEMP_LEFTOVERS=' .. tostring(leftovers),",
  '}',
  'uv.fs_link = original_link',
  "vim.fn.writefile(out, os.getenv('NB_TEST_OUT'))",
}, {
  NB_MARKER_RACE_PROJECT = marker_race_key,
  NB_NEW_TRUST_SRC = marker_race_src,
  NB_NEW_TRUST_DEST = marker_race_dest,
})
check('marker race phase 1 exits cleanly', marker_race_p1_result.code, 0)
check('marker race fault hook fired', marker_race_p1_out:find('HOOK=true', 1, true) ~= nil, true)
check('marker race newer decision preserved', marker_race_p1_out:find('DECISION=false', 1, true) ~= nil, true)
check('marker race newer trust file survives', marker_race_p1_out:find('TRUST_EXISTS=true', 1, true) ~= nil, true)
check('marker race trust marker absent', marker_race_p1_out:find('TRUST_MARKER=false', 1, true) ~= nil, true)
check('marker race global marker withheld', marker_race_p1_out:find('GLOBAL_MARKER=false', 1, true) ~= nil, true)
check('marker race removes private temp files', marker_race_p1_out:find('TEMP_LEFTOVERS=0', 1, true) ~= nil, true)

local marker_race_p2_result, marker_race_p2_out = run_child('marker_fault_race_p2', {
  "local state = require('netbeans_lsp.state')",
  "local activation = require('netbeans_lsp.activation')",
  "local legacy = require('netbeans_lsp.legacy')",
  'local data = state.data_base()',
  "vim.fn.writefile({",
  "  'DECISION=' .. tostring(activation.get_decision(os.getenv('NB_MARKER_RACE_PROJECT'))),",
  "  'TRUST_MARKER=' .. tostring(vim.fn.filereadable(legacy.file_marker_path(nil, 'trust.json')) == 1),",
  "  'GLOBAL_MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1),",
  "}, os.getenv('NB_TEST_OUT'))",
}, { NB_MARKER_RACE_PROJECT = marker_race_key })
check('marker race retry exits cleanly', marker_race_p2_result.code, 0)
check('marker race retry keeps newer decision', marker_race_p2_out:find('DECISION=false', 1, true) ~= nil, true)
check('marker race retry marks file done', marker_race_p2_out:find('TRUST_MARKER=true', 1, true) ~= nil, true)
check('marker race retry completes globally', marker_race_p2_out:find('GLOBAL_MARKER=true', 1, true) ~= nil, true)

-- Repeated lookups in one session do not rescan the legacy directory.
local scan_data_root = use_env('single_scan')
write_file(vim.fs.joinpath(scan_data_root, 'nb-lsp', 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false }),
})
local scan_result, scan_out = run_child('single_scan_child', {
  "local state = require('netbeans_lsp.state')",
  "local legacy = require('netbeans_lsp.legacy')",
  "local uv = vim.uv or vim.loop",
  'local original_scandir = uv.fs_scandir',
  "local legacy_dir = vim.fs.joinpath(vim.fn.stdpath('data'), 'nb-lsp')",
  'local scans = 0',
  'uv.fs_scandir = function(path, ...)',
  '  if path == legacy_dir then scans = scans + 1 end',
  '  return original_scandir(path, ...)',
  'end',
  'state.data_base()',
  'state.data_base()',
  'uv.fs_scandir = original_scandir',
  "vim.fn.writefile({ 'SCANS=' .. tostring(scans), 'MARKER=' .. tostring(vim.fn.filereadable(legacy.marker_path()) == 1) }, os.getenv('NB_TEST_OUT'))",
}, {})
check('single scan child exits cleanly', scan_result.code, 0)
check('repeated lookups scan legacy once', scan_out:find('SCANS=1', 1, true) ~= nil, true)
check('single scan creates durable marker', scan_out:find('MARKER=true', 1, true) ~= nil, true)

-- Concurrent first-use migration converges without overwriting or temp leaks.
local conc_data_root = use_env('concurrent_migration')
local conc_legacy = vim.fs.joinpath(conc_data_root, 'nb-lsp')
local conc_new = vim.fs.joinpath(conc_data_root, 'netbeans-lsp.nvim')
write_file(vim.fs.joinpath(conc_legacy, 'setup-full.json'), {
  vim.json.encode({ ['maven.enabled'] = false }),
})
write_file(vim.fs.joinpath(conc_legacy, 'trust.json'), {
  vim.json.encode({ version = 1, projects = {} }),
})
write_file(vim.fs.joinpath(conc_legacy, 'manifest.json'), { vim.json.encode({ marker = 'legacy' }) })
local conc_script = vim.fs.joinpath(tmp, 'concurrent_child.lua')
write_file(conc_script, {
  "local state = require('netbeans_lsp.state')",
  'state.data_base()',
})
local conc_proc_a = vim.system({
  vim.v.progpath, '--headless', '-u', 'NONE', '--cmd', 'set rtp^=' .. repo_root, '-l', conc_script,
}, { text = true, env = child_env({}) })
local conc_proc_b = vim.system({
  vim.v.progpath, '--headless', '-u', 'NONE', '--cmd', 'set rtp^=' .. repo_root, '-l', conc_script,
}, { text = true, env = child_env({}) })
local conc_a = conc_proc_a:wait()
local conc_b = conc_proc_b:wait()
check('concurrent migration child A exits cleanly', conc_a.code, 0)
check('concurrent migration child B exits cleanly', conc_b.code, 0)
check('concurrent migration copied prefs', vim.fn.filereadable(vim.fs.joinpath(conc_new, 'setup-full.json')), 1)
check('concurrent migration copied trust', vim.fn.filereadable(vim.fs.joinpath(conc_new, 'trust.json')), 1)
check('concurrent migration copied manifest', vim.fn.filereadable(vim.fs.joinpath(conc_new, 'manifest.json')), 1)
check('concurrent migration marker exists', vim.fn.filereadable(legacy.marker_path()), 1)
check('concurrent migration leaves no temp files', #vim.fn.globpath(conc_new, '*legacy-tmp-*', false, true), 0)

-- Actual `:checkhealth netbeans-lsp.nvim` discovery with a dotted name.
use_env('health')
local health_out = vim.fs.joinpath(tmp, 'health_out.txt')
local health_script = vim.fs.joinpath(tmp, 'health_discovery.lua')
write_file(health_script, {
  "vim.cmd('checkhealth netbeans-lsp.nvim')",
  'local text = ""',
  'local ok = vim.wait(5000, function()',
  "  text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\\n')",
  "  return text:find('netbeans-lsp.nvim', 1, true) ~= nil",
  "    and (text:find('plugin is not set up', 1, true) ~= nil or text:find('installation data:', 1, true) ~= nil)",
  'end, 20)',
  "vim.fn.writefile({",
  "  'OK=' .. tostring(ok),",
  "  'DISCOVERED=' .. tostring(text:find('netbeans-lsp.nvim', 1, true) ~= nil),",
  "  'NOT_FOUND=' .. tostring(text:find('not found', 1, true) ~= nil),",
  "  'CHECK_RAN=' .. tostring(text:find('plugin is not set up', 1, true) ~= nil or text:find('installation data:', 1, true) ~= nil),",
  "}, os.getenv('NB_HEALTH_OUT'))",
  "vim.cmd(ok and 'qa!' or 'cq!')",
})
local health_result = vim.system({
  vim.v.progpath,
  '--headless',
  '-u',
  'NONE',
  '--cmd',
  'set rtp^=' .. repo_root,
  '-l',
  health_script,
}, {
  text = true,
  env = child_env({ NB_HEALTH_OUT = health_out }),
}):wait()
local health_text = read_text(health_out) or ''
check('checkhealth child exits cleanly', health_result.code, 0)
check('checkhealth dotted name discovered', health_text:find('DISCOVERED=true', 1, true) ~= nil, true)
check('checkhealth dotted name ran check', health_text:find('CHECK_RAN=true', 1, true) ~= nil, true)
check(
  'checkhealth dotted name not reported missing',
  health_text:find('NOT_FOUND=false', 1, true) ~= nil,
  true
)

vim.env.HOME = saved_env.HOME
vim.env.JAVA_HOME = saved_env.JAVA_HOME
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('RENAME PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d rename checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
