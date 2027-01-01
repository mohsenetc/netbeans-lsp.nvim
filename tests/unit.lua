--- Self-contained unit checks for netbeans-lsp.nvim modules.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/unit.lua

local root = require('netbeans_lsp.root')
local progress = require('netbeans_lsp.progress')
local jdk = require('netbeans_lsp.jdk')
local gradle = require('netbeans_lsp.gradle')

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

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local function fixture(name, files)
  local dir = vim.fs.joinpath(tmp, name)
  for path, lines in pairs(files) do
    write_file(vim.fs.joinpath(dir, path), lines)
  end
  return dir
end

-- Root resolution -----------------------------------------------------------

local maven = fixture('maven-multi', {
  ['pom.xml'] = {
    '<project><modelVersion>4.0.0</modelVersion><modules>',
    '  <module>lib</module><!-- comment -->',
    '  <module>app</module>',
    '</modules></project>',
  },
  ['lib/pom.xml'] = { '<project><modelVersion>4.0.0</modelVersion></project>' },
  ['app/pom.xml'] = { '<project><modelVersion>4.0.0</modelVersion></project>' },
  ['app/src/main/java/A.java'] = { 'class A {}' },
  ['lib/src/main/java/B.java'] = { 'class B {}' },
})
-- The real fixtures list each module from the aggregator.
local nested_git = fixture('repo/examples/demo', {
  ['pom.xml'] = { '<project><modules><module>lib</module></modules></project>' },
  ['lib/pom.xml'] = { '<project></project>' },
  ['lib/src/Lib.java'] = { 'class Lib {}' },
})
check('maven module resolves to aggregator', root.resolve(maven .. '/app/src/main/java/A.java').root, maven)
check('maven sibling module resolves to aggregator', root.resolve(maven .. '/lib/src/main/java/B.java').root, maven)
check('maven root kind', root.resolve(maven .. '/app/src/main/java/A.java').kind, 'maven')

local nested_maven = fixture('maven-nested', {
  ['pom.xml'] = { '<project><modules><module>inner</module></modules></project>' },
  ['inner/pom.xml'] = { '<project><modules><module>module</module></modules></project>' },
  ['inner/module/pom.xml'] = { '<project></project>' },
  ['inner/module/src/M.java'] = { 'class M {}' },
  ['inner/module/examples/standalone/pom.xml'] = { '<project></project>' },
  ['inner/module/examples/standalone/src/S.java'] = { 'class S {}' },
})
check('outermost maven aggregator wins', root.resolve(nested_maven .. '/inner/module/src/M.java').root, nested_maven)
check(
  'unlisted nested maven build keeps its own root',
  root.resolve(nested_maven .. '/inner/module/examples/standalone/src/S.java').root,
  nested_maven .. '/inner/module/examples/standalone'
)

local gradle_fixture = fixture('gradle-multi', {
  ['settings.gradle'] = { "include 'app'" },
  ['app/build.gradle'] = { '' },
  ['app/src/A.java'] = { 'class A {}' },
  ['nested/settings.gradle'] = { '' },
  ['nested/src/N.java'] = { 'class N {}' },
})
check('gradle subproject resolves to settings root', root.resolve(gradle_fixture .. '/app/src/A.java').root, gradle_fixture)
check('nested gradle settings build keeps its own root', root.resolve(gradle_fixture .. '/nested/src/N.java').root, gradle_fixture .. '/nested')

local repo = vim.fs.joinpath(tmp, 'repo')
vim.fn.mkdir(vim.fs.joinpath(repo, '.git'), 'p')
local nested_info = root.resolve(nested_git .. '/lib/src/Lib.java')
check('maven build inside git checkout uses build root', nested_info.root, nested_git)
check('enclosing git root recorded', nested_info.git_root, repo)

local git_only = fixture('only-git/src', { ['X.java'] = { 'class X {}' } })
vim.fn.mkdir(vim.fs.joinpath(tmp, 'only-git', '.git'), 'p')
check('git fallback root', root.resolve(git_only .. '/X.java').root, tmp .. '/only-git')
check('no build or git has no root', root.resolve(tmp .. '/plain/A.java').root, nil)

-- Progress helpers -----------------------------------------------------------

local wrapped = progress.wrap('short\n' .. string.rep('word ', 40) .. string.rep('x', 60), 40)
local wrap_ok = true
for _, line in ipairs(vim.split(wrapped, '\n')) do
  if vim.fn.strdisplaywidth(line) > 40 then
    wrap_ok = false
  end
end
check('wrap respects width', wrap_ok, true)
check('wrap keeps explicit lines', vim.split(wrapped, '\n')[1], 'short')
check('maven error line', progress.is_failure_line('[ERROR] boom'), true)
check('maven build failure line', progress.is_failure_line('BUILD FAILURE'), true)
check('maven reactor failure line', progress.is_failure_line('app ........ FAILURE [  1.2 s]'), true)
check('gradle task failure line', progress.is_failure_line('> Task :compileJava FAILED'), true)
check('gradle failure header', progress.is_failure_line('FAILURE: Build failed with an exception.'), true)
check('success line', progress.is_success_line('BUILD SUCCESS'), true)
check('normal task line is not failure', progress.is_failure_line('> Task :compileJava'), false)
check('timing noise filtered', progress.is_important_failure_line('Total time: 1.340 s'), false)
check('error detail kept', progress.is_important_failure_line('Failed to execute goal on project app'), true)

-- Progress state machine without touching the UI.
local orig_notify = vim.notify
vim.notify = function() end
progress.setup({ progress = false })
progress.on_progress(4242, { token = 'a', value = { kind = 'begin', title = 'Collecting workspace projects...' } })
progress.on_progress(4242, { token = 'b', value = { kind = 'begin', title = 'Background scanning of projects...', message = 'Collecting project dependencies' } })
progress.on_progress(4242, { token = 'b', value = { kind = 'report', percentage = 42, message = 'Collecting project dependencies' } })
progress.on_progress(4242, { token = 'b', value = { kind = 'end' } })
progress.on_progress(4242, { token = 'a', value = { kind = 'end' } })
local st = progress.client_state(4242)
check('progress state created', type(st), 'table')
check('progress tokens cleared', next(st.tokens), nil)
check('mark indexed once', progress.mark_indexed(4242), true)
check('mark indexed idempotent', progress.mark_indexed(4242), false)
check('indexed flag', progress.client_state(4242).indexed, true)
progress.detach(4242)
progress.teardown()
vim.notify = orig_notify

-- JDK metadata ---------------------------------------------------------------

local fake_jdk = fixture('fake-jdk', {
  ['release'] = { 'JAVA_VERSION="17.0.21"', 'IMPLEMENTOR="TestVendor"' },
  ['bin/java'] = { '#!/bin/sh' },
})
vim.fn.setfperm(fake_jdk .. '/bin/java', 'rwxr-xr-x')
local home, err = jdk.resolve_home(fake_jdk)
check('resolve jdk home', home, fake_jdk)
check('resolve jdk error', err, nil)
local info = jdk.info(fake_jdk)
check('jdk version', info.version, '17.0.21')
check('jdk spec version', info.spec_version, '17')
check('jdk vendor', info.vendor, 'TestVendor')
local bundle = fixture('fake-bundle', {
  ['Contents/Home/release'] = { 'JAVA_VERSION="21.0.1"', 'IMPLEMENTOR="Vendor"' },
  ['Contents/Home/bin/java'] = { '#!/bin/sh' },
})
vim.fn.setfperm(bundle .. '/Contents/Home/bin/java', 'rwxr-xr-x')
check('mac bundle resolves Contents/Home', jdk.resolve_home(bundle), bundle .. '/Contents/Home')
check('non-jdk path rejected', jdk.resolve_home(tmp), nil)

-- Gradle runtime preparation --------------------------------------------------

local function new_session()
  local dir = vim.fs.joinpath(tmp, 'session-' .. tostring(vim.uv.hrtime()))
  local userdir = vim.fs.joinpath(dir, 'userdir')
  vim.fn.mkdir(userdir, 'p')
  return {
    dir = dir,
    userdir = userdir,
    stderr_log = vim.fs.joinpath(dir, 'logs', 'server-stderr.log'),
    output_log = vim.fs.joinpath(dir, 'logs', 'server-output.log'),
    messages_log = vim.fs.joinpath(userdir, 'var', 'log', 'messages.log'),
  }
end

local project = fixture('gradle-project', {
  ['settings.gradle'] = { '' },
  ['gradle.properties'] = { 'org.gradle.caching=true' },
})
local session = new_session()
local resolution = gradle.prepare(session, project, fake_jdk)
check('gradle prepare no error', resolution.error, nil)
check('gradle prepare effective', resolution.effective, 'gradle_jdk')
check('gradle prepare platform id', resolution.platform_id, 'netbeans_lsp_jdk_17')
local platform_file = session.userdir .. '/config/Services/Platforms/org-netbeans-api-java-Platform/netbeans_lsp_jdk_17.xml'
check('platform definition written', vim.fn.filereadable(platform_file), 1)
if vim.fn.filereadable(platform_file) == 1 then
  local xml = table.concat(vim.fn.readfile(platform_file), '\n')
  check('platform xml ant name', xml:find('platform.ant.name" value="netbeans_lsp_jdk_17"', 1, true) ~= nil, true)
  check('platform xml spec property', xml:find('java.specification.version" value="17"', 1, true) ~= nil, true)
  check('platform xml jdkhome', xml:find('file://', 1, true) ~= nil, true)
end
local prefs = gradle.read_properties(session.userdir .. '/config/Preferences/org/netbeans/modules/gradle.properties')
check('gradle preference written', prefs.javaRuntimeId, 'netbeans_lsp_jdk_17')

local hinted = fixture('gradle-hinted', {
  ['settings.gradle'] = { '' },
  ['gradle.properties'] = { 'netbeans.hint.jdkPlatform=jdk-17-custom', '# comment' },
})
local hinted_session = new_session()
local hinted_resolution = gradle.prepare(hinted_session, hinted, fake_jdk)
check('project hint id used for platform', hinted_resolution.platform_id, 'jdk-17-custom')
local hinted_prefs = gradle.read_properties(hinted_session.userdir .. '/config/Preferences/org/netbeans/modules/gradle.properties')
check('project hint id used for preference', hinted_prefs.javaRuntimeId, 'jdk-17-custom')
check(
  'project hint platform xml written',
  vim.fn.filereadable(hinted_session.userdir .. '/config/Services/Platforms/org-netbeans-api-java-Platform/jdk-17-custom.xml'),
  1
)

local no_jdk_session = new_session()
local no_jdk_resolution = gradle.prepare(no_jdk_session, hinted, nil)
check('hint without gradle_jdk errors', type(no_jdk_resolution.error), 'string')
if type(no_jdk_resolution.error) == 'string' then
  check('hint error names platform', no_jdk_resolution.error:find('jdk%-17%-custom') ~= nil, true)
  check('hint error mentions gradle_jdk', no_jdk_resolution.error:find('gradle_jdk', 1, true) ~= nil, true)
end

local default_hint = fixture('gradle-default-hint', {
  ['settings.gradle'] = { '' },
  ['gradle.properties'] = { 'netbeans.hint.jdkPlatform=default_platform' },
})
local default_session = new_session()
local default_resolution = gradle.prepare(default_session, default_hint, nil)
check('default_platform hint uses server JDK', default_resolution.effective, 'server')
check('default_platform hint has no error', default_resolution.error, nil)

local function_jdk = fixture('gradle-function-jdk', { ['settings.gradle'] = { '' } })
local function_session = new_session()
local function_resolution = gradle.prepare(function_session, function_jdk, function(dir)
  return dir == function_jdk and fake_jdk or nil
end)
check('gradle_jdk function receives root', function_resolution.effective, 'gradle_jdk')
check('gradle_jdk function resolution', function_resolution.jdk_home, fake_jdk)

local bad_session = new_session()
local bad_resolution = gradle.prepare(bad_session, function_jdk, tmp .. '/missing-jdk')
check('invalid gradle_jdk reports error', type(bad_resolution.error), 'string')

-- Preserves unrelated preferences in an existing file.
local pref_path = vim.fs.joinpath(bad_session.userdir, 'config/Preferences/org/netbeans/modules/gradle.properties')
write_file(pref_path, { 'someOtherSetting=true' })
local ok_write = gradle.prepare(bad_session, function_jdk, fake_jdk)
check('prepare overwrites preference cleanly', ok_write.error, nil)
local pref_lines = table.concat(vim.fn.readfile(pref_path), '\n')
check('preference keeps existing keys', pref_lines:find('someOtherSetting=true', 1, true) ~= nil, true)
check('preference contains javaRuntimeId', pref_lines:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil, true)

-- State: unique session records, binding, retries, cmd_cwd-only launches ------

local old_cache = vim.env.XDG_CACHE_HOME
local temp_cache = vim.fs.joinpath(tmp, 'xdg-cache')
vim.env.XDG_CACHE_HOME = temp_cache
local state = require('netbeans_lsp.state')
local state_cfg_a = {}
local state_cfg_b = {}
local launch_a = state.new_launch(tmp .. '/same-root', state_cfg_a)
local launch_b = state.new_launch(tmp .. '/same-root', state_cfg_b)
check('same-root launches use unique directories', launch_a.dir ~= launch_b.dir, true)
check('launch records live under test cache', vim.startswith(launch_a.dir, temp_cache), true)
local bound_a = state.attach_client({ id = 5201, config = state_cfg_a })
local bound_b = state.attach_client({ id = 5202, config = state_cfg_b })
check('first launch binds its own record', bound_a.dir, launch_a.dir)
check('second launch binds its own record', bound_b.dir, launch_b.dir)
check('launch binding is consumed', state_cfg_a._netbeans_lsp_session, nil)

local failed_cfg = {}
local failed_launch = state.new_launch(tmp .. '/same-root', failed_cfg)
local retry_cfg = {}
local retry_launch = state.new_launch(tmp .. '/same-root', retry_cfg)
local retry_bound = state.attach_client({ id = 5203, config = retry_cfg })
check('retry binds its own record, not stale launch', retry_bound.dir, retry_launch.dir)
check('stale launch has different directory', failed_launch.dir ~= retry_launch.dir, true)

local cwd_cfg = { root_dir = nil, cmd_cwd = tmp .. '/cwd-only' }
local cwd_launch = state.new_launch(cwd_cfg.cmd_cwd, cwd_cfg)
local cwd_bound = state.attach_client({ id = 5204, config = cwd_cfg })
check('cmd_cwd-only launch binds its record', cwd_bound.dir, cwd_launch.dir)

-- Progress: single-action prompts are never auto-answered ---------------------
local single_params = {
  type = 2,
  message = 'Apply changes?',
  actions = { { title = 'Yes' } },
}
local single_st = { seen_messages = {}, messages = {} }
local saved_notify = vim.notify
vim.notify = function() end
local single_result = progress._handle_show_message_request(5301, single_st, single_params)
vim.notify = saved_notify
check('single action is not auto-answered in headless', single_result == vim.NIL, true)

-- With a UI, a single action still prompts and returns the user's choice.
local saved_list_uis = vim.api.nvim_list_uis
local saved_ui_select = vim.ui.select
local prompted_items
vim.api.nvim_list_uis = function()
  return { {} }
end
vim.ui.select = function(items, _, on_choice)
  prompted_items = items
  on_choice(items[1])
end
vim.notify = function() end
local interactive_result
local interactive_done = false
local interactive_st = { seen_messages = {}, messages = {} }
local co = coroutine.create(function()
  interactive_result = progress._handle_show_message_request(5303, interactive_st, single_params)
  interactive_done = true
end)
coroutine.resume(co)
vim.wait(500, function()
  return interactive_done
end, 10)
vim.notify = saved_notify
vim.api.nvim_list_uis = saved_list_uis
vim.ui.select = saved_ui_select
check('single action prompts with a UI', prompted_items ~= nil and #prompted_items, 1)
check('single action returns user choice', interactive_result and interactive_result.title, 'Yes')

-- Progress: long stdIO=false tail carries the failure marker without newline ---
local tail_cfg = { cmd_cwd = tmp .. '/output-tail' }
local tail_session = state.new_launch(tail_cfg.cmd_cwd, tail_cfg)
local tail_client = { id = 5304, config = tail_cfg }
state.attach_client(tail_client)
progress.attach(tail_client)
local tail_notes = {}
vim.notify = function(msg, level)
  tail_notes[#tail_notes + 1] = { msg = msg, level = level }
end
local tail_handlers = progress.handlers()
local tail_ctx = { client_id = 5304 }
tail_handlers['output/reset'](nil, 'Priming app', tail_ctx)
tail_handlers['output/write'](nil, {
  outputName = 'Priming app',
  message = '[ERROR] ' .. string.rep('x', 700),
  stdIO = false,
}, tail_ctx)
local tail_notified = vim.wait(1500, function()
  return #tail_notes > 0
end, 20)
vim.notify = saved_notify
check('long non-stdio error notifies without close', tail_notified, true)
local tail_st = progress.client_state(5304)
check('long non-stdio error recorded', tail_st and tail_st.failures and #tail_st.failures, 1)
progress.detach(5304)
state.detach_client(5304)

-- Progress: final unterminated [ERROR] line is reported on output/close ------
local out_cfg = {}
local out_session = state.new_launch(tmp .. '/output-close', out_cfg)
local out_client = { id = 5302, config = out_cfg }
state.attach_client(out_client)
progress.setup({ progress = false })
progress.attach(out_client)
local out_notes = {}
vim.notify = function(msg, level)
  out_notes[#out_notes + 1] = { msg = msg, level = level }
end
local out_handlers = progress.handlers()
local out_ctx = { client_id = 5302 }
out_handlers['output/reset'](nil, 'Priming app', out_ctx)
out_handlers['output/write'](nil, {
  outputName = 'Priming app',
  message = 'Scanning...\n',
  stdIO = true,
}, out_ctx)
out_handlers['output/write'](nil, {
  outputName = 'Priming app',
  message = '[ERROR] final unterminated error',
  stdIO = true,
}, out_ctx)
local close_result = out_handlers['output/close'](nil, 'Priming app', out_ctx)
check('output/close responds to server request', close_result == vim.NIL, true)
local notified = vim.wait(1500, function()
  return #out_notes > 0
end, 20)
vim.notify = saved_notify
check('unterminated error notifies after close', notified, true)
check('failure notification mentions failed', out_notes[1] and out_notes[1].msg:find('failed', 1, true) ~= nil, true)
local out_st = progress.client_state(5302)
check('close failure recorded in state', out_st and out_st.failures and #out_st.failures, 1)
local out_log_text = vim.fn.filereadable(out_session.output_log) == 1
  and table.concat(vim.fn.readfile(out_session.output_log), '\n')
  or ''
check('captured log contains final error line', out_log_text:find('[ERROR] final unterminated error', 1, true) ~= nil, true)
progress.detach(5302)
state.detach_client(5302)

-- Health: padded NetBeans log header keys and root override resolution --------

local healthcheck = require('netbeans_lsp.healthcheck')
local header_path = vim.fs.joinpath(tmp, 'messages.log')
write_file(header_path, {
  'Product Version         = vsc 32.0.1-build   ',
  '  Java; VM; Vendor        = 21.0.13.1; OpenJDK; Eclipse Adoptium   ',
  '  Java Home               = /opt/jdk-21   ',
})
local header = healthcheck._log_header(header_path)
check('padded log key product', header and header.product, 'vsc 32.0.1-build')
check('padded log key runtime', header and header.runtime, '21.0.13.1; OpenJDK; Eclipse Adoptium')
check('padded log key java home', header and header.java_home, '/opt/jdk-21')

local override_fixture = fixture('health-root', {
  ['pom.xml'] = { '<project><modules><module>sub</module></modules></project>' },
  ['sub/pom.xml'] = { '<project></project>' },
  ['sub/custom.marker'] = { '' },
  ['sub/src/A.java'] = { 'class A {}' },
})
local java_buf = vim.api.nvim_create_buf(true, false)
vim.api.nvim_buf_set_name(java_buf, override_fixture .. '/sub/src/A.java')
local default_root, default_source = healthcheck._resolve_project_root(java_buf, { lsp = {} })
check('health default root uses build markers', default_root, override_fixture)
check('health default root source', default_source, 'build markers')
local marker_root, marker_source = healthcheck._resolve_project_root(java_buf, {
  lsp = { root_markers = { 'custom.marker' } },
})
check('health root_markers override is respected', marker_root, override_fixture .. '/sub')
check('health root_markers source', marker_source, 'lsp.root_markers')
local dir_root, dir_source = healthcheck._resolve_project_root(java_buf, {
  lsp = {
    root_dir = override_fixture .. '/sub',
    root_markers = { 'pom.xml' },
  },
})
check('health root_dir takes precedence over root_markers', dir_root, override_fixture .. '/sub')
check('health root_dir source', dir_source, 'lsp.root_dir')
local fn_root, fn_source = healthcheck._resolve_project_root(java_buf, {
  lsp = {
    root_dir = function(_, on_dir)
      on_dir(override_fixture .. '/sub')
    end,
  },
})
check('health root_dir function is respected', fn_root, override_fixture .. '/sub')
check('health root_dir function source', fn_source, 'lsp.root_dir')
local pending_root, pending_source, _, pending_flag = healthcheck._resolve_project_root(java_buf, {
  lsp = {
    root_dir = function(_, on_dir)
      vim.schedule(function()
        on_dir(override_fixture .. '/sub')
      end)
    end,
  },
})
check('async root_dir does not assert a root synchronously', pending_root, nil)
check('async root_dir is marked pending', pending_flag, true)
check('async root_dir source', pending_source, 'lsp.root_dir')

-- setup() redefinition must clear stale root selection keys and preserve ----
-- preexisting native configuration (settings, on_attach, ...).
local plugin = require('netbeans_lsp')
local test_launcher = vim.fn.exepath('/bin/sh')
if test_launcher == '' then
  test_launcher = '/bin/sh'
end
local preserved_on_attach = function() end
vim.lsp.config['netbeans'] = {}
vim.lsp.config('netbeans', {
  settings = { preserved = { value = 'yes' } },
  on_attach = preserved_on_attach,
})
plugin.setup({ launcher = test_launcher })
local resolved_cfg = vim.lsp.config['netbeans']
check('setup default uses root_dir function', type(resolved_cfg.root_dir), 'function')
check('setup default has no root_markers', resolved_cfg.root_markers, nil)
check(
  'setup preserves native settings',
  vim.tbl_get(resolved_cfg, 'settings', 'preserved', 'value'),
  'yes'
)
check('setup preserves native on_attach', resolved_cfg.on_attach, preserved_on_attach)
plugin.setup({ launcher = test_launcher, lsp = { root_markers = { 'custom.marker' } } })
resolved_cfg = vim.lsp.config['netbeans']
check('re-setup with root_markers wraps root_dir for preflight', type(resolved_cfg.root_dir), 'function')
check('re-setup with root_markers sets policy markers', vim.inspect(plugin.config.root_policy.root_markers), vim.inspect({ 'custom.marker' }))
check('re-setup with root_markers sets markers', vim.inspect(resolved_cfg.root_markers), vim.inspect({ 'custom.marker' }))
check('re-setup preserves native settings', vim.tbl_get(resolved_cfg, 'settings', 'preserved', 'value'), 'yes')
check('re-setup preserves native on_attach', resolved_cfg.on_attach, preserved_on_attach)
plugin.setup({ launcher = test_launcher, lsp = { root_dir = override_fixture .. '/sub' } })
resolved_cfg = vim.lsp.config['netbeans']
check('re-setup with root_dir clears root_markers', resolved_cfg.root_markers, nil)
check('re-setup with root_dir wraps root_dir for preflight', type(resolved_cfg.root_dir), 'function')
check('re-setup with root_dir preserves policy root_dir', plugin.config.root_policy.root_dir, override_fixture .. '/sub')
check('root_dir re-setup preserves native settings', vim.tbl_get(resolved_cfg, 'settings', 'preserved', 'value'), 'yes')
plugin.setup({ launcher = test_launcher })
resolved_cfg = vim.lsp.config['netbeans']
check('re-setup default restores root_dir function', type(resolved_cfg.root_dir), 'function')
check('re-setup default clears old root_markers', resolved_cfg.root_markers, nil)

-- checkhealth output must reflect the configured root override.
plugin.setup({ launcher = test_launcher, lsp = { root_markers = { 'custom.marker' } } })
local original_health = vim.health
local health_lines_seen = {}
local function mock_health()
  vim.health = {
    start = function() end,
    ok = function(msg)
      health_lines_seen[#health_lines_seen + 1] = msg
    end,
    info = function(msg)
      health_lines_seen[#health_lines_seen + 1] = msg
    end,
    warn = function(msg)
      health_lines_seen[#health_lines_seen + 1] = msg
    end,
    error = function(msg)
      health_lines_seen[#health_lines_seen + 1] = msg
    end,
  }
end
mock_health()
healthcheck.check()
local health_seen_text = table.concat(health_lines_seen, '\n')
check(
  'health output uses root_markers override',
  health_seen_text:find('project root: ' .. override_fixture .. '/sub (from lsp.root_markers)', 1, true) ~= nil,
  true
)
check(
  'health output does not report default aggregator under override',
  health_seen_text:find('project root: ' .. override_fixture .. ' (maven', 1, true) == nil,
  true
)

-- Attached client root wins over recomputing an async root_dir callback.
local saved_get_clients = vim.lsp.get_clients
local attached_root = override_fixture .. '/sub'
vim.lsp.get_clients = function(filter)
  if filter and filter.name == 'netbeans' then
    return { { id = 6101, config = { root_dir = attached_root } } }
  end
  return {}
end
plugin.setup({
  launcher = test_launcher,
  lsp = {
    root_dir = function(_, on_dir)
      vim.schedule(function()
        on_dir(attached_root)
      end)
    end,
  },
})
health_lines_seen = {}
mock_health()
healthcheck.check()
local attached_health_text = table.concat(health_lines_seen, '\n')
check(
  'health uses attached client root for async root_dir',
  attached_health_text:find('project root: ' .. attached_root .. ' (from attached client)', 1, true) ~= nil,
  true
)

-- Without a client, a pending async callback is reported as pending, not as no root.
vim.lsp.get_clients = function()
  return {}
end
plugin.setup({
  launcher = test_launcher,
  lsp = {
    root_dir = function(_, on_dir)
      vim.schedule(function()
        on_dir(attached_root)
      end)
    end,
  },
})
health_lines_seen = {}
mock_health()
healthcheck.check()
local pending_health_text = table.concat(health_lines_seen, '\n')
check(
  'health reports pending async root_dir instead of no root',
  pending_health_text:find('project root pending', 1, true) ~= nil
    and pending_health_text:find('no project root found', 1, true) == nil,
  true
)
vim.health = original_health
vim.lsp.get_clients = saved_get_clients
vim.api.nvim_buf_delete(java_buf, { force = true })

for _, dir in ipairs({
  launch_a.dir,
  launch_b.dir,
  failed_launch.dir,
  retry_launch.dir,
  cwd_launch.dir,
  out_session.dir,
  tail_session.dir,
}) do
  vim.fn.delete(dir, 'rf')
end
state.detach_client(5201)
state.detach_client(5202)
state.detach_client(5203)
state.detach_client(5204)
vim.env.XDG_CACHE_HOME = old_cache
progress.teardown()

-- Configuration and installation profiles ------------------------------------

local config = require('netbeans_lsp.config')
local default_cfg, default_err = config.resolve({})
check('config resolves default profile', default_err, nil)
check('default profile is full', default_cfg and default_cfg.profile, 'full')
check('full profile enables maven', config.feature(default_cfg, 'maven'), true)
check('full profile enables gradle', config.feature(default_cfg, 'gradle'), true)
check('full profile enables shortcuts', config.feature(default_cfg, 'shortcuts'), true)
check('full profile enables which-key', config.feature(default_cfg, 'which_key'), true)
check('default auto install enabled', default_cfg and default_cfg.auto_install, true)
check('default netbeans version pinned', default_cfg and default_cfg.netbeans.version, config.NETBEANS_VERSION)
check('default activation markers exclude git', vim.tbl_contains(default_cfg.activation.markers, '.git'), false)
check('default activation markers include pom', vim.tbl_contains(default_cfg.activation.markers, 'pom.xml'), true)
check('default reload markers include gradle properties', vim.tbl_contains(config.RELOAD_MARKERS, 'gradle.properties'), true)
check('default reload markers include maven config', vim.tbl_contains(config.RELOAD_MARKERS, '.mvn/maven.config'), true)

local core_cfg, core_err = config.resolve({ profile = 'core' })
check('core profile resolves', core_err, nil)
check('core profile maven disabled', config.feature(core_cfg, 'maven'), false)
check('core profile gradle disabled', config.feature(core_cfg, 'gradle'), false)
check('core profile shortcuts disabled', config.feature(core_cfg, 'shortcuts'), false)
check('core profile which-key disabled', config.feature(core_cfg, 'which_key'), false)

local override_cfg = config.resolve({
  profile = 'core',
  maven = { enabled = true },
  gradle = { keymaps = { build = '<leader>xx' } },
})
check('core profile can opt into maven', config.feature(override_cfg, 'maven'), true)
check('core profile keeps gradle disabled', config.feature(override_cfg, 'gradle'), false)
check('gradle keymap override merged', override_cfg.gradle.keymaps.build, '<leader>xx')
check('gradle keymap defaults preserved', override_cfg.gradle.keymaps.picker, '<leader>Gg')

local full_disable_cfg = config.resolve({ profile = 'full', gradle = { enabled = false } })
check('full profile can disable gradle', config.feature(full_disable_cfg, 'gradle'), false)
check('full profile maven still enabled', config.feature(full_disable_cfg, 'maven'), true)

local marker_cfg = config.resolve({
  activation = { markers = { 'custom.build' }, gradle_projects = true },
})
check('activation markers replace defaults', vim.inspect(marker_cfg.activation.markers), vim.inspect({ 'custom.build' }))

local no_gradle_cfg = config.resolve({
  profile = 'core',
  activation = { gradle_projects = false },
})
check('gradle_projects=false filters gradle markers', vim.tbl_contains(no_gradle_cfg.activation.markers, 'build.gradle'), false)
check('gradle_projects=false keeps maven markers', vim.tbl_contains(no_gradle_cfg.activation.markers, 'pom.xml'), true)

local bad_cfg, bad_cfg_err = config.resolve({ profile = 'unknown' })
check('invalid profile returns nil', bad_cfg, nil)
check('invalid profile explains error', type(bad_cfg_err) == 'string' and bad_cfg_err:find('unknown profile', 1, true) ~= nil, true)

local input_opts = { profile = 'full', lsp = { settings = { a = 1 } } }
local resolved_input = config.resolve(input_opts)
resolved_input.lsp.settings.a = 2
check('config resolve does not mutate caller options', input_opts.lsp.settings.a, 1)

local repo_dir = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))))
local fixtures_dir = vim.fs.joinpath(repo_dir, 'tests', 'fixtures')
local maven_fixture_root = vim.fs.joinpath(fixtures_dir, 'maven-app')
local gradle_fixture_root = vim.fs.joinpath(fixtures_dir, 'gradle-app')
local lombok_fixture_root = vim.fs.joinpath(fixtures_dir, 'lombok-app')
local maven_fixture_info = root.resolve(vim.fs.joinpath(maven_fixture_root, 'src', 'main', 'java', 'demo', 'App.java'))
check('maven fixture resolves to its root', maven_fixture_info.root, maven_fixture_root)
check('maven fixture kind', maven_fixture_info.kind, 'maven')
local gradle_fixture_info = root.resolve(vim.fs.joinpath(gradle_fixture_root, 'src', 'main', 'java', 'demo', 'App.java'))
check('gradle fixture resolves to its root', gradle_fixture_info.root, gradle_fixture_root)
check('gradle fixture kind', gradle_fixture_info.kind, 'gradle')
local gradle_project = require('netbeans_lsp.integrations.gradle').resolve_project(gradle_fixture_root)
check('gradle fixture wrapper version', gradle_project and gradle_project.wrapper_version, '8.8')
check(
  'lombok fixture pins compatible version',
  table.concat(vim.fn.readfile(vim.fs.joinpath(lombok_fixture_root, 'pom.xml')), '\n'):find('1.18.48', 1, true) ~= nil,
  true
)
check(
  'fixture sources present',
  vim.fn.filereadable(vim.fs.joinpath(maven_fixture_root, 'src', 'main', 'java', 'demo', 'Greeter.java'))
    + vim.fn.filereadable(vim.fs.joinpath(gradle_fixture_root, 'src', 'main', 'java', 'demo', 'Greeter.java'))
    + vim.fn.filereadable(vim.fs.joinpath(lombok_fixture_root, 'src', 'main', 'java', 'demo', 'User.java')),
  3
)

local lazyvim = require('netbeans_lsp.integrations.lazyvim')
local spec = lazyvim.spec({ profile = 'full', jdk_home = '/tmp/jdk' })
check('lazy spec name', spec.name, 'netbeans-lsp.nvim')
check('lazy spec directory is repository root', spec.dir, repo_dir)
check('lazy spec entry point exists beneath dir', vim.fn.filereadable(spec.dir .. '/lua/netbeans_lsp/init.lua'), 1)
check('lazy spec declares maven dependency', spec.dependencies[1][1], 'oclay1st/maven.nvim')
check('lazy spec declares overseer dependency', spec.dependencies[2][1], 'stevearc/overseer.nvim')
check('lazy spec passes opts', spec.opts.jdk_home, '/tmp/jdk')
check('lazy spec does not load lazily', spec.lazy, false)
local core_spec = lazyvim.spec({ profile = 'core' })
check('core spec declares no integration dependencies', #core_spec.dependencies, 0)
local maven_only_spec = lazyvim.spec({ profile = 'full', gradle = { enabled = false } })
check('disabled gradle omitted from deps', #maven_only_spec.dependencies, 2)
check('enabled maven kept in deps', maven_only_spec.dependencies[1][1], 'oclay1st/maven.nvim')
local plain = lazyvim.plain({ profile = 'core' })
check('plain install path is repository root', plain.rtp, repo_dir)
check('plain install entry point exists', vim.fn.filereadable(plain.rtp .. '/lua/netbeans_lsp/init.lua'), 1)
check('plain install exposes setup', type(plain.setup), 'function')

local build_root_spec = dofile(repo_dir .. '/lazyvim.lua')
check('root lazy spec builder is callable', type(build_root_spec), 'function')
local root_spec = build_root_spec({ profile = 'full' })
check('root lazy spec returns a spec list', type(root_spec) == 'table' and #root_spec, 1)
check('root lazy spec resolves repository dir', root_spec[1].dir, repo_dir)
check('root lazy spec declares full dependencies', #root_spec[1].dependencies, 3)
check('root lazy spec sets full profile', root_spec[1].opts.profile, 'full')
local root_core_spec = build_root_spec({ profile = 'core' })
check('root core spec has no integration dependencies', #root_core_spec[1].dependencies, 0)
check('root core spec keeps core profile', root_core_spec[1].opts.profile, 'core')
local root_default_spec = build_root_spec()
check('root lazy spec defaults to full', root_default_spec[1].opts.profile, 'full')

-- Boolean shortcut toggle and invalid option shapes through setup() --------
local saved_setup_notify = vim.notify
local setup_notes = {}
vim.notify = function(msg, level)
  setup_notes[#setup_notes + 1] = { msg = msg, level = level }
end
plugin.setup({ launcher = test_launcher, shortcuts = false })
check('setup shortcuts=false clears setup error', plugin.config.setup_error, nil)
check('setup shortcuts=false disables shortcuts', plugin.config.features.shortcuts, false)
check('setup shortcuts=false keeps maven', plugin.config.features.maven, true)
check('setup shortcuts=false stores normalized option', plugin.config.options.shortcuts.enabled, false)
plugin.setup({ launcher = test_launcher, shortcuts = true })
check('setup shortcuts=true enables shortcuts', plugin.config.features.shortcuts, true)
plugin.setup({ launcher = test_launcher, maven = true })
check('setup invalid maven shape reports setup error', type(plugin.config.setup_error), 'string')
check(
  'setup invalid maven shape names option',
  type(plugin.config.setup_error) == 'string' and plugin.config.setup_error:find('maven', 1, true) ~= nil,
  true
)
check('setup invalid shape notifies', #setup_notes >= 1, true)
plugin.setup({ launcher = test_launcher, activation = { markers = 'pom.xml' } })
check(
  'setup invalid activation markers reports error',
  type(plugin.config.setup_error) == 'string' and plugin.config.setup_error:find('activation.markers', 1, true) ~= nil,
  true
)
plugin.setup({ launcher = test_launcher })
vim.notify = saved_setup_notify

-- Run the fresh-process native-configuration regression (module state is
-- snapshotted on first setup, so it needs its own Neovim process).
local this_file = debug.getinfo(1, 'S').source:sub(2)
local repo_root = vim.fs.dirname(vim.fs.dirname(this_file))
local native_script = vim.fs.joinpath(repo_root, 'tests', 'native_config.lua')
if vim.fn.filereadable(native_script) == 1 then
  local native_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    native_script,
  }, { text = true }):wait()
  check('native config regression process', native_result.code, 0)
  if native_result.code ~= 0 then
    io.stdout:write(native_result.stdout or '', native_result.stderr or '')
  end
end

-- Installer/download/lock checks run in a fresh process with isolated data dirs.
local installer_script = vim.fs.joinpath(repo_root, 'tests', 'installer.lua')
if vim.fn.filereadable(installer_script) == 1 then
  local installer_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    installer_script,
  }, { text = true }):wait()
  check('installer regression process', installer_result.code, 0)
  if installer_result.code ~= 0 then
    io.stdout:write(installer_result.stdout or '', installer_result.stderr or '')
  end
end

-- JDK detection/management checks run with isolated HOME/XDG state.
local jdk_script = vim.fs.joinpath(repo_root, 'tests', 'jdk.lua')
if vim.fn.filereadable(jdk_script) == 1 then
  local jdk_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    jdk_script,
  }, { text = true }):wait()
  check('JDK regression process', jdk_result.code, 0)
  if jdk_result.code ~= 0 then
    io.stdout:write(jdk_result.stdout or '', jdk_result.stderr or '')
  end
end

-- Activation/discovery/trust checks run with isolated data and native LSP.
local activation_script = vim.fs.joinpath(repo_root, 'tests', 'activation.lua')
if vim.fn.filereadable(activation_script) == 1 then
  local activation_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    activation_script,
  }, { text = true }):wait()
  check('activation regression process', activation_result.code, 0)
  if activation_result.code ~= 0 then
    io.stdout:write(activation_result.stdout or '', activation_result.stderr or '')
  end
end

-- Persistent index/cache lifecycle and commands run with isolated cache/data.
local index_script = vim.fs.joinpath(repo_root, 'tests', 'index.lua')
if vim.fn.filereadable(index_script) == 1 then
  local index_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    index_script,
  }, { text = true }):wait()
  check('index regression process', index_result.code, 0)
  if index_result.code ~= 0 then
    io.stdout:write(index_result.stdout or '', index_result.stderr or '')
  end
end

-- Maven integration checks run with isolated data/cache and stubbed maven.nvim.
local maven_script = vim.fs.joinpath(repo_root, 'tests', 'maven.lua')
if vim.fn.filereadable(maven_script) == 1 then
  local maven_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    maven_script,
  }, { text = true }):wait()
  check('Maven regression process', maven_result.code, 0)
  if maven_result.code ~= 0 then
    io.stdout:write(maven_result.stdout or '', maven_result.stderr or '')
  end
end

-- Gradle integration checks run with isolated data/cache and stubbed Overseer.
local gradle_script = vim.fs.joinpath(repo_root, 'tests', 'gradle.lua')
if vim.fn.filereadable(gradle_script) == 1 then
  local gradle_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    gradle_script,
  }, { text = true }):wait()
  check('Gradle regression process', gradle_result.code, 0)
  if gradle_result.code ~= 0 then
    io.stdout:write(gradle_result.stdout or '', gradle_result.stderr or '')
  end
end

-- Build-file reload detection checks.
local reload_script = vim.fs.joinpath(repo_root, 'tests', 'reload.lua')
if vim.fn.filereadable(reload_script) == 1 then
  local reload_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    reload_script,
  }, { text = true }):wait()
  check('reload regression process', reload_result.code, 0)
  if reload_result.code ~= 0 then
    io.stdout:write(reload_result.stdout or '', reload_result.stderr or '')
  end
end

-- Status, commands, and conflict detection checks.
local status_script = vim.fs.joinpath(repo_root, 'tests', 'status.lua')
if vim.fn.filereadable(status_script) == 1 then
  local status_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    status_script,
  }, { text = true }):wait()
  check('status regression process', status_result.code, 0)
  if status_result.code ~= 0 then
    io.stdout:write(status_result.stdout or '', status_result.stderr or '')
  end
end

-- Milestone 2.5 benchmark helper checks.
local bench_script = vim.fs.joinpath(repo_root, 'tests', 'bench.lua')
if vim.fn.filereadable(bench_script) == 1 then
  local bench_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    bench_script,
  }, { text = true }):wait()
  check('bench regression process', bench_result.code, 0)
  if bench_result.code ~= 0 then
    io.stdout:write(bench_result.stdout or '', bench_result.stderr or '')
  end
end

-- Milestone 3 archive/source navigation checks.
local archive_script = vim.fs.joinpath(repo_root, 'tests', 'archive.lua')
if vim.fn.filereadable(archive_script) == 1 then
  local archive_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    archive_script,
  }, { text = true }):wait()
  check('archive regression process', archive_result.code, 0)
  if archive_result.code ~= 0 then
    io.stdout:write(archive_result.stdout or '', archive_result.stderr or '')
  end
end

-- Milestone 4 dap integration checks.
local dap_script = vim.fs.joinpath(repo_root, 'tests', 'dap.lua')
if vim.fn.filereadable(dap_script) == 1 then
  local dap_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    dap_script,
  }, { text = true }):wait()
  check('dap regression process', dap_result.code, 0)
  if dap_result.code ~= 0 then
    io.stdout:write(dap_result.stdout or '', dap_result.stderr or '')
  end
end

-- Run panel, streaming compile, application capture, and F5/command UI checks.
for _, spec in ipairs({
  { name = 'run panel', file = 'run_panel.lua' },
  { name = 'dap compile stream', file = 'dap_stream.lua' },
  { name = 'dap app launch', file = 'dap_app.lua' },
  { name = 'shared run stop', file = 'run_stop.lua' },
  { name = 'run UI commands', file = 'run_ui.lua' },
}) do
  local script = vim.fs.joinpath(repo_root, 'tests', spec.file)
  if vim.fn.filereadable(script) == 1 then
    local result = vim.system({
      vim.v.progpath,
      '--headless',
      '-u',
      'NONE',
      '--cmd',
      'set rtp^=' .. repo_root,
      '-l',
      script,
    }, { text = true }):wait()
    check(spec.name .. ' regression process', result.code, 0)
    if result.code ~= 0 then
      io.stdout:write(result.stdout or '', result.stderr or '')
    end
  end
end

local wizard_result = vim.system({
  vim.v.progpath, '--headless', '-u', 'NONE', '--cmd', 'set rtp^=' .. repo_root,
  '-l', vim.fs.joinpath(repo_root, 'tests', 'wizard.lua'),
}, { text = true }):wait()
check('wizard regression process', wizard_result.code, 0)
if wizard_result.code ~= 0 then
  io.stdout:write(wizard_result.stdout or '', wizard_result.stderr or '')
end

-- Milestone 5 refactoring prompt checks.
local refactoring_script = vim.fs.joinpath(repo_root, 'tests', 'refactoring.lua')
if vim.fn.filereadable(refactoring_script) == 1 then
  local refactoring_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    refactoring_script,
  }, { text = true }):wait()
  check('refactoring regression process', refactoring_result.code, 0)
  if refactoring_result.code ~= 0 then
    io.stdout:write(refactoring_result.stdout or '', refactoring_result.stderr or '')
  end
end

-- Rename migration, runtime paths, and dotted checkhealth discovery checks.
local rename_script = vim.fs.joinpath(repo_root, 'tests', 'rename_compat.lua')
if vim.fn.filereadable(rename_script) == 1 then
  local rename_result = vim.system({
    vim.v.progpath,
    '--headless',
    '-u',
    'NONE',
    '--cmd',
    'set rtp^=' .. repo_root,
    '-l',
    rename_script,
  }, { text = true }):wait()
  check('rename compatibility regression process', rename_result.code, 0)
  if rename_result.code ~= 0 then
    io.stdout:write(rename_result.stdout or '', rename_result.stderr or '')
  end
end

vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
