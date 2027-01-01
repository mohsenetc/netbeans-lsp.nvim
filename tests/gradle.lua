--- Phase 2.7 checks: Gradle integration (Groovy/Kotlin project detection,
--- gradlew and wrapper version detection, shared JDK resolution, selectors
--- and symlink trust owners, trust gating/revalidation, on-demand task
--- discovery/caching/cancellation, Overseer registration/task definitions,
--- keymap preservation, and configuration validation).
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/gradle.lua

local uv = vim.uv or vim.loop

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

local function touch_dir(path)
  vim.fn.mkdir(path, 'p')
  return path
end

local function write_executable(path, lines)
  write_file(path, lines)
  vim.fn.setfperm(path, 'rwxr-xr-x')
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local saved_env = {
  HOME = vim.env.HOME,
  JAVA_HOME = vim.env.JAVA_HOME,
  PATH = vim.env.PATH,
  GRADLE_HOME = vim.env.GRADLE_HOME,
  GRADLE_USER_HOME = vim.env.GRADLE_USER_HOME,
  GRADLE_OPTS = vim.env.GRADLE_OPTS,
  JAVA_OPTS = vim.env.JAVA_OPTS,
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
}
vim.env.HOME = vim.fs.joinpath(tmp, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.JAVA_HOME = nil
vim.env.GRADLE_HOME = nil
vim.env.GRADLE_USER_HOME = nil
vim.env.GRADLE_OPTS = nil
vim.env.JAVA_OPTS = nil
vim.env.PATH = '/usr/bin:/bin:/usr/sbin:/sbin'
vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(tmp, 'config')

require('netbeans_lsp.progress').setup({ progress = false })
local notifications = {}
local original_notify = vim.notify
vim.notify = function(msg, level)
  notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end

local function last_notification_contains(text)
  for i = #notifications, 1, -1 do
    if notifications[i].msg:find(text, 1, true) then
      return true
    end
  end
  return false
end

-- Stub Overseer so module integration tests are deterministic and isolated
-- from runtimepath plugins. Real Overseer smoke coverage lives in
-- tests/gradle_overseer.lua.
local registered_providers = {}
local created_tasks = {}
local overseer_stub = {
  private_setup_calls = 0,
  toggle_calls = 0,
  setup_calls = 0,
}
function overseer_stub.private_setup()
  overseer_stub.private_setup_calls = overseer_stub.private_setup_calls + 1
  return true
end
function overseer_stub.new_task(defn)
  local task = {
    defn = defn,
    name = defn.name,
    cmd = defn.cmd,
    args = defn.args,
    cwd = defn.cwd,
    env = defn.env,
    metadata = defn.metadata,
    status = 'PENDING',
    started = false,
    stopped = false,
    disposed = false,
    opened = nil,
  }
  function task:start()
    self.started = true
    self.status = 'RUNNING'
    return true
  end
  function task:stop()
    self.stopped = true
    self.status = 'CANCELED'
    return true
  end
  function task:dispose()
    self.disposed = true
    self.status = 'DISPOSED'
    return true
  end
  function task:open_output(direction)
    self.opened = direction or 'float'
    return nil
  end
  created_tasks[#created_tasks + 1] = task
  return task
end
function overseer_stub.toggle()
  overseer_stub.toggle_calls = overseer_stub.toggle_calls + 1
end
package.loaded['overseer'] = overseer_stub
package.loaded['overseer.template'] = {
  register = function(provider)
    registered_providers[#registered_providers + 1] = provider
  end,
}

local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local state = require('netbeans_lsp.state')
local plugin = require('netbeans_lsp')
local gradle = require('netbeans_lsp.integrations.gradle')

local function make_fake_jdk(name, major, version)
  local home = touch_dir(vim.fs.joinpath(tmp, name))
  write_file(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="' .. tostring(version or (major .. '.0.1')) .. '"',
    'IMPLEMENTOR="Temurin"',
  })
  write_file(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(home, 'bin', 'java'), 'rwxr-xr-x')
  return home
end

local jdk17 = make_fake_jdk('gradle-jdk17', 17, '17.0.16')
local jdk21 = make_fake_jdk('gradle-jdk21', 21, '21.0.9')
local jdk11 = make_fake_jdk('gradle-jdk11', 11, '11.0.24')
local jdk8 = make_fake_jdk('gradle-jdk8', 8, '1.8.0_412')
local jdk_opts = {
  dirs = { jdk17, jdk21, jdk11, jdk8 },
  scan_system = false,
  toolchains = false,
  include_env = false,
}

local function make_cfg(extra)
  local opts = vim.tbl_deep_extend('force', {
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    progress = false,
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  }, extra or {})
  return config.resolve(opts)
end

local TASKS_OUTPUT = {
  '------------------------------------------------------------',
  "Tasks runnable from root project 'demo'",
  '------------------------------------------------------------',
  '',
  'Application tasks',
  '-----------------',
  'run - Runs this project as a JVM application',
  '',
  'Build tasks',
  '-----------',
  'assemble - Assembles the outputs of this project.',
  'build - Assembles and tests this project.',
  'customTask - Runs a custom workflow',
  'app:customTask',
  'clean - Deletes the build directory.',
  '',
  'Verification tasks',
  '------------------',
  'test - Runs the test suite.',
  '',
  'Rules',
  '-----',
  'Pattern: clean<TaskName>: Cleans the output files of a task.',
}

local function make_wrapper_script(marker, opts)
  opts = opts or {}
  local lines = {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nPWD=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$PWD\" \"$*\" >> '" .. marker .. "'",
  }
  if opts.tasks_output then
    lines[#lines + 1] = 'case "$*" in'
    lines[#lines + 1] = '  *tasks*)'
    if opts.tasks_sleep then
      lines[#lines + 1] = '    sleep ' .. opts.tasks_sleep
    end
    lines[#lines + 1] = "    cat <<'TASKOUT'"
    vim.list_extend(lines, opts.tasks_output)
    lines[#lines + 1] = 'TASKOUT'
    lines[#lines + 1] = '    exit 0'
    lines[#lines + 1] = '    ;;'
    lines[#lines + 1] = 'esac'
  end
  lines[#lines + 1] = 'case "$*" in'
  if opts.slow_tasks then
    lines[#lines + 1] = '  *tasks*) exec sleep 10 ;;'
  end
  lines[#lines + 1] = '  *slow*) exec sleep 10 ;;'
  lines[#lines + 1] = '  *fail*) echo "FAILURE: Build failed with an exception." >&2; exit 1 ;;'
  lines[#lines + 1] = 'esac'
  lines[#lines + 1] = 'exit "${GRADLE_TEST_EXIT:-0}"'
  return lines
end

local function make_project(name, opts)
  opts = opts or {}
  local root = touch_dir(vim.fs.joinpath(tmp, name))
  local settings = opts.kotlin and 'settings.gradle.kts' or 'settings.gradle'
  local build = opts.kotlin and 'build.gradle.kts' or 'build.gradle'
  write_file(vim.fs.joinpath(root, settings), opts.settings or { "rootProject.name = 'demo'" })
  write_file(vim.fs.joinpath(root, build), opts.build or {
    opts.kotlin and 'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }'
      or "java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }",
  })
  write_file(vim.fs.joinpath(root, 'src', 'main', 'java', 'Main.java'), { 'class Main {}' })
  if opts.wrapper ~= false then
    local wrapper_version = opts.wrapper_version or '8.3'
    write_file(vim.fs.joinpath(root, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-' .. wrapper_version .. '-bin.zip',
    })
    local marker = opts.marker or vim.fs.joinpath(tmp, name .. '-wrapper.log')
    write_executable(vim.fs.joinpath(root, 'gradlew'), make_wrapper_script(marker, opts))
  end
  return root
end

local function make_symlink(target, link)
  vim.fn.mkdir(vim.fs.dirname(link), 'p')
  local ok = uv.fs_symlink(target, link)
  return ok
end

-- Project/wrapper/DSL detection ---------------------------------------------

local function test_project_detection()
  local marker = vim.fs.joinpath(tmp, 'detect-wrapper.log')
  local groovy = make_project('gradle-groovy', { marker = marker, wrapper_version = '8.3' })
  local project = gradle.resolve_project(vim.fs.joinpath(groovy, 'src', 'main', 'java', 'Main.java'))
  check('groovy project resolves root', project and project.root, groovy)
  check('groovy project kind gradle', project and project.kind, 'gradle')
  check('groovy project dsl', project and project.dsl, 'groovy')
  check('groovy settings file detected', project and project.settings_file, vim.fs.joinpath(groovy, 'settings.gradle'))
  check('groovy build file detected', project and project.build_file, vim.fs.joinpath(groovy, 'build.gradle'))
  check('groovy build files list', project and vim.inspect(project.build_files), vim.inspect({
    vim.fs.joinpath(groovy, 'settings.gradle'),
    vim.fs.joinpath(groovy, 'build.gradle'),
  }))
  check('wrapper script detected', project and project.wrapper, vim.fs.joinpath(groovy, 'gradlew'))
  check('wrapper executable detected', project and project.wrapper_executable, true)
  check('wrapper version parsed', project and project.wrapper_version, '8.3')
  check(
    'wrapper properties detected',
    project and project.wrapper_properties,
    vim.fs.joinpath(groovy, 'gradle', 'wrapper', 'gradle-wrapper.properties')
  )

  local kotlin_marker = vim.fs.joinpath(tmp, 'detect-kts.log')
  local kotlin = make_project('gradle-kotlin', {
    kotlin = true,
    marker = kotlin_marker,
    wrapper_version = '8.5',
    build = { 'kotlin { jvmToolchain(17) }' },
  })
  local kproject = gradle.resolve_project(kotlin)
  check('kotlin project resolves root', kproject and kproject.root, kotlin)
  check('kotlin project dsl', kproject and kproject.dsl, 'kotlin')
  check('kotlin settings detected', kproject and kproject.settings_file, vim.fs.joinpath(kotlin, 'settings.gradle.kts'))
  check('kotlin build detected', kproject and kproject.build_file, vim.fs.joinpath(kotlin, 'build.gradle.kts'))
  check('kotlin wrapper version parsed', kproject and kproject.wrapper_version, '8.5')

  local subproject = make_project('gradle-multi', {
    settings = { "include 'app'" },
    build = { '' },
    wrapper = false,
  })
  write_file(vim.fs.joinpath(subproject, 'app', 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(subproject, 'app', 'src', 'main', 'java', 'App.java'), { 'class App {}' })
  check(
    'gradle subproject resolves settings root',
    gradle.resolve_project(vim.fs.joinpath(subproject, 'app', 'src', 'main', 'java', 'App.java')).root,
    subproject
  )
  local nested = make_project('gradle-multi/nested', { kotlin = true, wrapper_version = '8.8' })
  check('nested kotlin gradle build keeps own root', gradle.resolve_project(nested).root, nested)

  local non_gradle = touch_dir(vim.fs.joinpath(tmp, 'not-gradle'))
  write_file(vim.fs.joinpath(non_gradle, 'README.md'), { 'hi' })
  check('non-gradle directory rejected', gradle.resolve_project(non_gradle), nil)

  -- A gradle wrapper file without execute permission is reported, not bypassed.
  local bad_wrapper = make_project('gradle-bad-wrapper', { wrapper = false })
  write_file(vim.fs.joinpath(bad_wrapper, 'gradlew'), { '#!/bin/sh', 'exit 0' })
  local bad_project = gradle.resolve_project(bad_wrapper)
  check('non-executable wrapper still detected', bad_project and bad_project.wrapper, vim.fs.joinpath(bad_wrapper, 'gradlew'))
  local bad_res, bad_err = gradle.resolve_executable(bad_project, { cfg = {} })
  check('non-executable wrapper rejected', bad_res, nil)
  check(
    'non-executable wrapper error actionable',
    type(bad_err) == 'string' and bad_err:find('not executable', 1, true) ~= nil,
    true
  )

  -- Wrapper search stops at a Git boundary.
  local outer = make_project('gradle-outer', { wrapper = true })
  local inner = make_project('gradle-outer/inner', { wrapper = false })
  write_file(vim.fs.joinpath(inner, '.git', 'HEAD'), { 'ref: refs/heads/main' })
  local inner_project = gradle.resolve_project(inner)
  check('wrapper search stops at git boundary', inner_project and inner_project.wrapper, nil)

  -- Wrapper properties with escaped colon parse.
  local props_project = make_project('gradle-props', { wrapper = false })
  write_file(vim.fs.joinpath(props_project, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0-bin.zip',
  })
  check('wrapper version escaped URL', gradle.resolve_project(props_project).wrapper_version, '9.0')
end

local function test_executable_resolution()
  local marker = vim.fs.joinpath(tmp, 'exec-wrapper.log')
  local root = make_project('gradle-exec', { marker = marker })
  local wrapper = vim.fs.joinpath(root, 'gradlew')
  local r = gradle.resolve_executable(root, { cfg = {} })
  check('wrapper preferred as executable', r and r.executable, wrapper)
  check('wrapper source', r and r.source, 'gradlew')
  check('wrapper flag set', r and r.wrapper, true)
  check('wrapper version available', r and r.wrapper_version, '8.3')

  local no_wrapper = make_project('gradle-exec-nowrapper', { wrapper = false })
  local gradle_home = touch_dir(vim.fs.joinpath(tmp, 'gradle-home'))
  local home_exe = vim.fs.joinpath(gradle_home, 'bin', 'gradle')
  write_executable(home_exe, { '#!/bin/sh', 'exit 0' })
  vim.env.GRADLE_HOME = gradle_home
  local home_res = gradle.resolve_executable(no_wrapper, { cfg = {} })
  check('GRADLE_HOME fallback', home_res and home_res.executable, home_exe)
  check('GRADLE_HOME source', home_res and home_res.source, 'GRADLE_HOME')
  vim.env.GRADLE_HOME = nil

  local path_bin = touch_dir(vim.fs.joinpath(tmp, 'gradle-path-bin'))
  local path_exe = vim.fs.joinpath(path_bin, 'gradle')
  write_executable(path_exe, { '#!/bin/sh', 'exit 0' })
  local saved_path = vim.env.PATH
  vim.env.PATH = path_bin
  local path_res = gradle.resolve_executable(no_wrapper, { cfg = {} })
  check('PATH gradle fallback', path_res and path_res.executable, path_exe)
  check('PATH gradle source', path_res and path_res.source, 'PATH (gradle)')

  vim.env.PATH = touch_dir(vim.fs.joinpath(tmp, 'gradle-empty-path'))
  local none_res, none_err = gradle.resolve_executable(no_wrapper, { cfg = {} })
  check('missing Gradle returns nil', none_res, nil)
  check(
    'missing Gradle error actionable',
    type(none_err) == 'string' and none_err:find('Gradle executable not found', 1, true) ~= nil,
    true
  )
  vim.env.PATH = saved_path
end

-- Shared JDK resolution -----------------------------------------------------

local function test_shared_jdk_resolution()
  local root = make_project('gradle-jdk-shared', { wrapper_version = '8.3' })
  local cfg_common = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    jdk = { scan_system = false, toolchains = false },
  })
  vim.env.JAVA_HOME = jdk17
  local resolver = plugin._gradle_jdk_resolver(cfg_common)
  local importer_res = resolver(root)
  check('importer gradle resolver chooses JDK 17', importer_res and importer_res.home, jdk17)
  check('importer gradle resolver effective', importer_res and importer_res.effective, 'gradle_jdk')
  local runner_res = gradle.resolve_jdk(cfg_common, root, { ensure_jdk = false })
  check('runner shared resolver chooses same JDK', runner_res and runner_res.home, importer_res and importer_res.home)
  check('runner shared resolver effective', runner_res and runner_res.effective, 'gradle_jdk')
  check('runner shared resolver wrapper version', runner_res and runner_res.gradle_version, '8.3')
  check('shared resolution does not mutate JAVA_HOME', vim.env.JAVA_HOME, jdk17)

  -- Gradle 8.3 supports up to Java 20; env JDK 21 must fail the same way.
  vim.env.JAVA_HOME = jdk21
  local importer_bad = resolver(root)
  check('importer rejects incompatible JDK 21 for Gradle 8.3', type(importer_bad and importer_bad.error), 'string')
  local runner_bad = gradle.resolve_jdk(cfg_common, root, { ensure_jdk = false })
  check('runner rejects incompatible JDK 21 for Gradle 8.3', type(runner_bad and runner_bad.error), 'string')
  check(
    'runner incompatibility error mentions no compatible JDK',
    runner_bad and runner_bad.error:find('no compatible JDK', 1, true) ~= nil,
    true
  )

  -- Wrapper 8.5 allows Java 21 and target 17 can fall back to newer JDK.
  local root85 = make_project('gradle-jdk-shared-85', { wrapper_version = '8.5' })
  local importer_85 = resolver(root85)
  check('importer fallback picks compatible JDK 21', importer_85 and importer_85.home, jdk21)
  local runner_85 = gradle.resolve_jdk(cfg_common, root85, { ensure_jdk = false })
  check('runner fallback picks same compatible JDK 21', runner_85 and runner_85.home, jdk21)

  -- Wrapper properties inherited from an enclosing checkout still constrain
  -- the runtime JDK identically for the importer and task runner.
  local inherited = make_project('gradle-inherited-wrapper', {
    wrapper = true,
    wrapper_version = '8.3',
    build = { '' },
  })
  local inherited_child = make_project('gradle-inherited-wrapper/service', {
    wrapper = false,
  })
  write_file(vim.fs.joinpath(inherited_child, 'settings.gradle'), { '' })
  local inherited_project = gradle.resolve_project(inherited_child)
  check('inherited wrapper found for subproject', inherited_project and inherited_project.wrapper, vim.fs.joinpath(inherited, 'gradlew'))
  check('inherited wrapper version detected', inherited_project and inherited_project.wrapper_version, '8.3')
  vim.env.JAVA_HOME = jdk21
  local inherited_importer = resolver(inherited_child)
  check(
    'importer applies inherited wrapper compatibility',
    inherited_importer and type(inherited_importer.error) == 'string'
      and inherited_importer.error:find('no compatible JDK', 1, true) ~= nil,
    true
  )
  local inherited_runner = gradle.resolve_jdk(cfg_common, inherited_child, {
    ensure_jdk = false,
    jdk_opts = jdk_opts,
  })
  check('runner selects JDK 17 using inherited wrapper version', inherited_runner and inherited_runner.home, jdk17)
  check('runner records inherited wrapper version', inherited_runner and inherited_runner.gradle_version, '8.3')
  vim.env.JAVA_HOME = jdk21

  -- Explicit gradle_jdk (string and function) keeps working and bypasses wrapper clamp.
  local explicit_cfg = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    gradle_jdk = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local explicit = gradle.resolve_jdk(explicit_cfg, root, { ensure_jdk = false })
  check('explicit gradle_jdk string selected', explicit and explicit.home, jdk21)
  check('explicit gradle_jdk effective', explicit and explicit.effective, 'gradle_jdk')
  local fn_cfg = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    gradle_jdk = function(path)
      check('gradle_jdk function receives root', path, root)
      return jdk17
    end,
    jdk = { scan_system = false, toolchains = false },
  })
  local fn_res = gradle.resolve_jdk(fn_cfg, root, { ensure_jdk = false })
  check('gradle_jdk function selected', fn_res and fn_res.home, jdk17)
  local bad_fn_cfg = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    gradle_jdk = function()
      error('gradle resolver boom')
    end,
    jdk = { scan_system = false, toolchains = false },
  })
  local bad_fn = gradle.resolve_jdk(bad_fn_cfg, root, { ensure_jdk = false })
  check(
    'gradle_jdk function error surfaced',
    bad_fn and type(bad_fn.error) == 'string' and bad_fn.error:find('gradle resolver boom', 1, true) ~= nil,
    true
  )
  local bad_path_cfg = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    gradle_jdk = vim.fs.joinpath(tmp, 'missing-gradle-jdk'),
    jdk = { scan_system = false, toolchains = false },
  })
  local bad_path = gradle.resolve_jdk(bad_path_cfg, root, { ensure_jdk = false })
  check('invalid explicit gradle_jdk errors', type(bad_path and bad_path.error), 'string')

  -- default_platform hint uses the server JDK, ignoring explicit gradle_jdk.
  local default_hint = make_project('gradle-default-hint', { wrapper = false, build = { '' } })
  write_file(vim.fs.joinpath(default_hint, 'gradle.properties'), { 'netbeans.hint.jdkPlatform=default_platform' })
  local hint_cfg = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    gradle_jdk = jdk17,
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local hint_res = gradle.resolve_jdk(hint_cfg, default_hint, { ensure_jdk = false })
  check('default_platform hint effective server', hint_res and hint_res.effective, 'server')
  check('default_platform hint uses server JDK home', hint_res and hint_res.home, jdk21)

  -- Custom hint with no project target relies on gradle_jdk registration.
  local custom_hint = make_project('gradle-custom-hint', { wrapper = false, build = { '' } })
  write_file(vim.fs.joinpath(custom_hint, 'gradle.properties'), { 'netbeans.hint.jdkPlatform=jdk-17-custom' })
  local custom_hint_res = gradle.resolve_jdk(cfg_common, custom_hint, { ensure_jdk = false })
  check(
    'custom hint without gradle_jdk errors',
    type(custom_hint_res and custom_hint_res.error) == 'string' and custom_hint_res.error:find('jdk%-17%-custom') ~= nil,
    true
  )

  -- Optional automatic JDK ensure path still goes through shared resolver.
  local auto_project = make_project('gradle-auto-jdk', { wrapper_version = '8.3' })
  local installer = require('netbeans_lsp.installer')
  local original_ensure_jdk = installer.ensure_jdk
  local ensure_calls = 0
  local ensured_request
  installer.ensure_jdk = function(_, request)
    ensure_calls = ensure_calls + 1
    ensured_request = request
    return {
      home = jdk17,
      info = { home = jdk17, major = 17, version = '17.0.16', vendor = 'Temurin' },
      source = 'managed (17)',
      installed = true,
    }, nil
  end
  local auto_cfg = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = true,
    jdk = { scan_system = false, toolchains = false, auto_install = true },
  })
  local ensured = gradle.resolve_jdk(auto_cfg, auto_project, {
    ensure_jdk = true,
    jdk_opts = { dirs = {}, scan_system = false, toolchains = false, include_env = false },
  })
  check('runner auto-ensure succeeds', ensured and ensured.error, nil)
  check('runner auto-ensure selected JDK 17', ensured and ensured.home, jdk17)
  check('runner auto-ensure requested Java 17', ensured_request and ensured_request.major, 17)
  check('runner auto-ensure called installer once', ensure_calls, 1)
  local disabled = gradle.resolve_jdk(auto_cfg, auto_project, {
    ensure_jdk = false,
    jdk_opts = { dirs = {}, scan_system = false, toolchains = false, include_env = false },
  })
  check('ensure_jdk=false does not install', ensure_calls, 1)
  check('ensure_jdk=false reports missing JDK', type(disabled and disabled.error), 'string')
  installer.ensure_jdk = original_ensure_jdk
  vim.env.JAVA_HOME = jdk21
end

-- Invocation safety, selectors, symlink owners -------------------------------

local function test_invocation_and_trust_roots()
  local marker = vim.fs.joinpath(tmp, 'invoke-wrapper.log')
  local root = make_project('gradle-invoke', { marker = marker, wrapper_version = '8.3' })
  local cfg = make_cfg()
  activation.save_trust({ projects = {} })
  vim.env.JAVA_HOME = jdk21
  local invocation, err = gradle.resolve_invocation({ 'build' }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('invocation resolves', type(invocation), 'table')
  check('invocation no error', err, nil)
  check('invocation wrapper', invocation and invocation.executable, vim.fs.joinpath(root, 'gradlew'))
  check('invocation cwd root', invocation and invocation.cwd, root)
  check('invocation root', invocation and invocation.root, root)
  check('invocation dsl', invocation and invocation.dsl, 'groovy')
  check('invocation wrapper version', invocation and invocation.wrapper_version, '8.3')
  check('invocation shared JDK selected', invocation and invocation.java_home, jdk17)
  check('invocation env JAVA_HOME', invocation and invocation.env and invocation.env.JAVA_HOME, jdk17)
  check(
    'invocation env PATH prefixed',
    invocation and invocation.env and invocation.env.PATH:find(jdk17 .. '/bin:', 1, true) == 1,
    true
  )
  check('invocation trust includes root', invocation and vim.tbl_contains(invocation.trust_roots, root), true)
  check('global JAVA_HOME unchanged after invocation', vim.env.JAVA_HOME, jdk21)

  local run = vim.system({
    invocation.executable,
    unpack(invocation.args),
  }, { cwd = invocation.cwd, env = invocation.env, text = true }):wait()
  check('wrapper launches with resolved invocation', run.code, 0)
  local marker_text = read_text(marker) or ''
  check('wrapper child sees project JAVA_HOME', marker_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
  check('wrapper child sees project cwd', marker_text:find('PWD=' .. root, 1, true) ~= nil, true)
  check('wrapper child receives args', marker_text:find('ARGS=build', 1, true) ~= nil, true)
  check('global JAVA_HOME still unchanged after spawn', vim.env.JAVA_HOME, jdk21)

  -- Custom args parsing does not use a shell.
  local split, split_err = gradle.split_args([[build --info -Dname="a b" 'two words']])
  check('split_args no error', split_err, nil)
  check('shell-like arg split', vim.inspect(split), vim.inspect({
    'build',
    '--info',
    '-Dname=a b',
    'two words',
  }))
  local bad_split, bad_split_err = gradle.split_args([[build "unterminated]])
  check('split_args rejects unterminated quote', bad_split, nil)
  check('split_args quote error', type(bad_split_err), 'string')

  -- Symlinked wrapper, build file, gradle.properties and wrapper properties
  -- outside the project root must contribute their real owners to trust.
  local symlink_root = make_project('gradle-symlink-root', { wrapper = false })
  local real_wrapper_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-real-wrapper'))
  local real_wrapper = vim.fs.joinpath(real_wrapper_dir, 'gradlew')
  write_executable(real_wrapper, make_wrapper_script(vim.fs.joinpath(tmp, 'symlink-wrapper.log')))
  make_symlink(real_wrapper, vim.fs.joinpath(symlink_root, 'gradlew'))
  local real_build_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-real-build'))
  local real_build = vim.fs.joinpath(real_build_dir, 'build.gradle')
  write_file(real_build, { 'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }' })
  vim.fn.delete(vim.fs.joinpath(symlink_root, 'build.gradle'))
  make_symlink(real_build, vim.fs.joinpath(symlink_root, 'build.gradle'))
  local real_props_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-real-props'))
  local real_props = vim.fs.joinpath(real_props_dir, 'gradle-wrapper.properties')
  write_file(real_props, {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
  })
  vim.fn.mkdir(vim.fs.joinpath(symlink_root, 'gradle', 'wrapper'), 'p')
  make_symlink(real_props, vim.fs.joinpath(symlink_root, 'gradle', 'wrapper', 'gradle-wrapper.properties'))
  local real_gp_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-real-properties'))
  local real_gp = vim.fs.joinpath(real_gp_dir, 'gradle.properties')
  write_file(real_gp, { 'org.gradle.caching=true' })
  make_symlink(real_gp, vim.fs.joinpath(symlink_root, 'gradle.properties'))

  local symlink_invocation = gradle.resolve_invocation({ 'build' }, {
    project = symlink_root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('symlink project invocation resolves', type(symlink_invocation), 'table')
  local roots = symlink_invocation and symlink_invocation.trust_roots or {}
  check('trust includes project root', vim.tbl_contains(roots, symlink_root), true)
  check('trust includes real wrapper owner', vim.tbl_contains(roots, real_wrapper_dir), true)
  check('trust includes real build owner', vim.tbl_contains(roots, real_build_dir), true)
  check('trust includes real wrapper properties owner', vim.tbl_contains(roots, real_props_dir), true)
  check('trust includes real gradle.properties owner', vim.tbl_contains(roots, real_gp_dir), true)

  -- Symlinked nested subproject build files contribute real trust owners too.
  local nested_symlink_root = make_project('gradle-nested-symlink-root', { wrapper = false })
  write_file(vim.fs.joinpath(nested_symlink_root, 'settings.gradle'), { "include 'app'" })
  local nested_real_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-nested-real'))
  local nested_real_build = vim.fs.joinpath(nested_real_dir, 'build.gradle')
  write_file(nested_real_build, { '' })
  vim.fn.mkdir(vim.fs.joinpath(nested_symlink_root, 'app'), 'p')
  make_symlink(nested_real_build, vim.fs.joinpath(nested_symlink_root, 'app', 'build.gradle'))
  write_executable(vim.fs.joinpath(nested_symlink_root, 'gradlew'), make_wrapper_script(vim.fs.joinpath(tmp, 'nested-symlink.log')))
  local nested_symlink_inv = gradle.resolve_invocation({ 'build' }, {
    project = nested_symlink_root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'nested symlinked build file real owner included in trust',
    nested_symlink_inv and vim.tbl_contains(nested_symlink_inv.trust_roots, nested_real_dir),
    true
  )

  -- Explicit denials inside a trusted root still need validation when a
  -- relevant build/wrapper file resolves to that denied owner.
  local denied_child = touch_dir(vim.fs.joinpath(tmp, 'gradle-denied-owner'))
  local denied_real_build = vim.fs.joinpath(denied_child, 'real-build.gradle')
  write_file(denied_real_build, { 'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }' })
  local denied_root = make_project('gradle-denied-root')
  vim.fn.delete(vim.fs.joinpath(denied_root, 'build.gradle'))
  make_symlink(denied_real_build, vim.fs.joinpath(denied_root, 'build.gradle'))
  activation.save_trust({ projects = {} })
  activation.set_trust(denied_root, true)
  activation.set_trust(denied_child, false)
  local nested_invocation = gradle.resolve_invocation({ 'build' }, {
    project = denied_root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'explicitly denied real owner included as trust root',
    nested_invocation and vim.tbl_contains(nested_invocation.trust_roots, denied_child),
    true
  )
  activation.save_trust({ projects = {} })

  -- Selectors: -p/--project-dir, -b, -c, -I and --include-build owners.
  local other = make_project('gradle-selector-other', { wrapper = false })
  local init_script = vim.fs.joinpath(tmp, 'gradle-selector-init', 'init.gradle')
  write_file(init_script, { '// init' })
  local include_dir = make_project('gradle-selector-include', { wrapper = false })
  local selected, selected_err = gradle.resolve_invocation({
    '-p',
    other,
    '--init-script=' .. init_script,
    '--include-build',
    include_dir,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('selector invocation resolves', type(selected), 'table')
  check('selector invocation no error', selected_err, nil)
  check('selector invocation root effective', selected and selected.root, other)
  local selected_roots = selected and selected.trust_roots or {}
  check('selector trust includes context root', vim.tbl_contains(selected_roots, root), true)
  check('selector trust includes selected project dir', vim.tbl_contains(selected_roots, other), true)
  check(
    'selector trust includes init script owner',
    vim.tbl_contains(selected_roots, vim.fs.dirname(init_script)),
    true
  )
  check('selector trust includes include-build dir', vim.tbl_contains(selected_roots, include_dir), true)

  -- Included builds require their own descriptor owners, including symlink
  -- real owners, under the same policy as the main build.
  local include_bad_root = make_project('gradle-include-bad', { wrapper = false, build = { '' } })
  write_file(vim.fs.joinpath(include_bad_root, 'settings.gradle'), { '' })
  local denied_descriptor_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-denied-descriptor'))
  local denied_descriptor = vim.fs.joinpath(denied_descriptor_dir, 'build.gradle')
  write_file(denied_descriptor, { '// denied included build' })
  vim.fn.delete(vim.fs.joinpath(include_bad_root, 'build.gradle'))
  make_symlink(denied_descriptor, vim.fs.joinpath(include_bad_root, 'build.gradle'))
  activation.save_trust({ projects = {} })
  activation.set_trust(root, true)
  activation.set_trust(include_bad_root, true)
  activation.set_trust(denied_descriptor_dir, false)
  local included_inv = gradle.resolve_invocation({
    '--include-build',
    include_bad_root,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'include-build root included in trust owners',
    included_inv and vim.tbl_contains(included_inv.trust_roots, include_bad_root),
    true
  )
  check(
    'included build denied descriptor real owner included in trust',
    included_inv and vim.tbl_contains(included_inv.trust_roots, denied_descriptor_dir),
    true
  )
  local included_task = gradle.run_task({ '--include-build', include_bad_root, 'build' }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('denied included build descriptor prevents task start', included_task, nil)
  activation.save_trust({ projects = {} })

  -- A project-directory selector or launch cwd inside a module of a
  -- different build must trust the enclosing settings root even when the
  -- selected module itself is trusted.
  local main_scoped = make_project('gradle-main-scope', {
    marker = vim.fs.joinpath(tmp, 'main-scope.log'),
  })
  local enclosing = touch_dir(vim.fs.joinpath(tmp, 'gradle-enclosing-build'))
  write_file(vim.fs.joinpath(enclosing, 'settings.gradle'), { "include 'app'" })
  write_file(vim.fs.joinpath(enclosing, 'build.gradle'), { '' })
  local enclosing_app = touch_dir(vim.fs.joinpath(enclosing, 'app'))
  write_file(vim.fs.joinpath(enclosing_app, 'build.gradle'), { '' })
  activation.save_trust({ projects = {} })
  activation.set_trust(main_scoped, true)
  activation.set_trust(enclosing_app, true)
  activation.set_trust(enclosing, false)

  local scoped_by_selector = gradle.resolve_invocation({
    '-p',
    enclosing_app,
    'help',
  }, {
    project = main_scoped,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('selector effective settings root resolved', scoped_by_selector and scoped_by_selector.root, enclosing)
  check(
    'selector enclosing settings root included in trust roots',
    scoped_by_selector and vim.tbl_contains(scoped_by_selector.trust_roots, enclosing),
    true
  )
  local scoped_selector_task = gradle.run_task({ '-p', enclosing_app, 'help' }, {
    project = main_scoped,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('denied enclosing settings root blocks selector task', scoped_selector_task, nil)

  local scoped_by_cwd = gradle.resolve_invocation({ 'help' }, {
    project = main_scoped,
    cfg = cfg,
    cwd = enclosing_app,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('cwd effective settings root resolved', scoped_by_cwd and scoped_by_cwd.root, enclosing)
  check('cwd launch cwd preserved', scoped_by_cwd and scoped_by_cwd.cwd, enclosing_app)
  check(
    'cwd enclosing settings root included in trust roots',
    scoped_by_cwd and vim.tbl_contains(scoped_by_cwd.trust_roots, enclosing),
    true
  )
  local scoped_cwd_task = gradle.run_task({ 'help' }, {
    project = main_scoped,
    cfg = cfg,
    cwd = enclosing_app,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('denied enclosing settings root blocks cwd task', scoped_cwd_task, nil)
  activation.save_trust({ projects = {} })

  -- Relative selectors and Gradle user homes resolve against the actual
  -- child cwd when base_cwd and cwd differ; task guard preserves both.
  local base_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-unequal-base'))
  local launch_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-unequal-launch'))
  local base_child = touch_dir(vim.fs.joinpath(base_dir, 'child'))
  local launch_child = touch_dir(vim.fs.joinpath(launch_dir, 'child'))
  write_file(vim.fs.joinpath(base_child, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(base_child, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(launch_child, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(launch_child, 'build.gradle'), { '' })
  activation.save_trust({ projects = {} })
  activation.set_trust(main_scoped, true)
  activation.set_trust(base_child, true)
  activation.set_trust(launch_child, true)
  local unequal_inv = gradle.resolve_invocation({
    '-p',
    'child',
    'help',
  }, {
    project = main_scoped,
    cfg = cfg,
    base_cwd = base_dir,
    cwd = launch_dir,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('relative selector resolves against launch cwd', unequal_inv and unequal_inv.root, launch_child)
  check('relative selector launch cwd preserved', unequal_inv and unequal_inv.cwd, launch_dir)
  check(
    'relative selector trust uses launch cwd target',
    unequal_inv and vim.tbl_contains(unequal_inv.trust_roots, launch_child),
    true
  )
  check(
    'relative selector trust omits base cwd target',
    unequal_inv and vim.tbl_contains(unequal_inv.trust_roots, base_child),
    false
  )
  local unequal_meta = unequal_inv and gradle.task_definition(unequal_inv).metadata.netbeans_lsp_gradle
  check('guard metadata preserves unequal base_cwd', unequal_meta and unequal_meta.base_cwd, base_dir)
  check('guard metadata preserves unequal cwd', unequal_meta and unequal_meta.cwd, launch_dir)
  activation.set_trust(launch_child, false)
  local unequal_guard_allowed, unequal_guard_err = gradle._prepare_task_start(unequal_meta, cfg)
  check('guard denies relative selector at launch cwd', unequal_guard_allowed, false)
  check(
    'guard relative selector error mentions untrusted root',
    type(unequal_guard_err) == 'string' and unequal_guard_err:find('not trusted', 1, true) ~= nil
      and unequal_guard_err:find(launch_child, 1, true) ~= nil,
    true
  )
  local unequal_task = gradle.run_task({ '-p', 'child', 'help' }, {
    project = main_scoped,
    cfg = cfg,
    base_cwd = base_dir,
    cwd = launch_dir,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('denied launch-cwd relative selector blocks task', unequal_task, nil)

  -- Relative Gradle home resolves against launch cwd too.
  write_file(vim.fs.joinpath(base_dir, 'relhome', 'init.d', 'base.gradle'), { '// base' })
  write_file(vim.fs.joinpath(launch_dir, 'relhome', 'init.d', 'launch.gradle'), { '// launch' })
  activation.save_trust({ projects = {} })
  activation.set_trust(main_scoped, true)
  activation.set_trust(launch_dir, true)
  activation.set_trust(base_dir, false)
  activation.set_trust(vim.fs.joinpath(launch_dir, 'relhome'), false)
  vim.env.GRADLE_USER_HOME = 'relhome'
  local rel_home_inv = gradle.resolve_invocation({ 'help' }, {
    project = main_scoped,
    cfg = cfg,
    base_cwd = base_dir,
    cwd = launch_dir,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('relative Gradle home resolves against launch cwd', rel_home_inv and rel_home_inv.gradle_user_home.path, vim.fs.joinpath(launch_dir, 'relhome'))
  check(
    'relative Gradle home denied launch owner included',
    rel_home_inv and vim.tbl_contains(rel_home_inv.trust_roots, vim.fs.joinpath(launch_dir, 'relhome')),
    true
  )
  vim.env.GRADLE_USER_HOME = nil
  activation.save_trust({ projects = {} })

  -- Effective Gradle user home precedence and init/config trust owners.
  -- Effective Gradle user home precedence and init/config trust owners.
  local normal_home = vim.fs.joinpath(vim.env.HOME, '.gradle')
  write_file(vim.fs.joinpath(normal_home, 'init.d', 'normal.gradle'), { '// routine normal home' })
  local default_inv = gradle.resolve_invocation({ 'build' }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  local normal_home_real = vim.uv.fs_realpath(normal_home) or normal_home
  check('default Gradle user home resolved', default_inv and default_inv.gradle_user_home and default_inv.gradle_user_home.path, normal_home_real)
  check('default Gradle user home source', default_inv and default_inv.gradle_user_home and default_inv.gradle_user_home.source, 'default')
  check(
    'routine normal Gradle user home is not gated',
    default_inv and vim.tbl_contains(default_inv.trust_roots, normal_home_real),
    false
  )
  vim.env.GRADLE_USER_HOME = normal_home
  local normal_env_inv = gradle.resolve_invocation({ 'build' }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'explicit normal Gradle user home remains ungated',
    normal_env_inv and vim.tbl_contains(normal_env_inv.trust_roots, normal_home_real),
    false
  )
  vim.env.GRADLE_USER_HOME = nil

  local gradle_user_home = touch_dir(vim.fs.joinpath(tmp, 'gradle-selector-user-home'))
  local user_home_script = vim.fs.joinpath(gradle_user_home, 'init.d', 'evil.gradle')
  write_file(user_home_script, { '// init script' })
  local with_user_home = gradle.resolve_invocation({
    '-g',
    gradle_user_home,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'gradle user home selector included in trust owners',
    with_user_home and vim.tbl_contains(with_user_home.trust_roots, gradle_user_home),
    true
  )
  check('gradle user home -g precedence source', with_user_home and with_user_home.gradle_user_home.source, '-g/--gradle-user-home')

  local home_a = touch_dir(vim.fs.joinpath(tmp, 'gradle-home-a'))
  local home_b = touch_dir(vim.fs.joinpath(tmp, 'gradle-home-b'))
  local home_c = touch_dir(vim.fs.joinpath(tmp, 'gradle-home-c'))
  local home_d = touch_dir(vim.fs.joinpath(tmp, 'gradle-home-d'))
  write_file(vim.fs.joinpath(home_a, 'init.d', 'a.gradle'), { '// a' })
  write_file(vim.fs.joinpath(home_b, 'init.d', 'b.gradle'), { '// b' })
  write_file(vim.fs.joinpath(home_c, 'init.d', 'c.gradle'), { '// c' })
  write_file(vim.fs.joinpath(home_d, 'init.d', 'd.gradle'), { '// d' })

  vim.env.GRADLE_USER_HOME = home_b
  local cli_prop_inv = gradle.resolve_invocation({
    '-Dgradle.user.home=' .. home_a,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('CLI -Dgradle.user.home overrides env', cli_prop_inv and cli_prop_inv.gradle_user_home.path, home_a)
  check('CLI -Dgradle.user.home source', cli_prop_inv and cli_prop_inv.gradle_user_home.source, '-Dgradle.user.home')
  check(
    'selected CLI user home init script owner gated',
    cli_prop_inv and vim.tbl_contains(cli_prop_inv.trust_roots, home_a),
    true
  )
  check(
    'unselected env user home not added to trust roots',
    cli_prop_inv and vim.tbl_contains(cli_prop_inv.trust_roots, home_b),
    false
  )

  local separated_cli_inv = gradle.resolve_invocation({
    '-D',
    'gradle.user.home=' .. home_a,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('separated -D gradle.user.home parsed', separated_cli_inv and separated_cli_inv.gradle_user_home.path, home_a)
  check(
    'separated -D user home init owner gated',
    separated_cli_inv and vim.tbl_contains(separated_cli_inv.trust_roots, home_a),
    true
  )
  local system_prop_inv = gradle.resolve_invocation({
    '--system-prop',
    'gradle.user.home=' .. home_a,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('--system-prop separate user home parsed', system_prop_inv and system_prop_inv.gradle_user_home.path, home_a)
  check(
    '--system-prop separate user home init owner gated',
    system_prop_inv and vim.tbl_contains(system_prop_inv.trust_roots, home_a),
    true
  )
  local system_prop_eq_inv = gradle.resolve_invocation({
    '--system-prop=gradle.user.home=' .. home_a,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('--system-prop= equals user home parsed', system_prop_eq_inv and system_prop_eq_inv.gradle_user_home.path, home_a)
  check(
    '--system-prop= equals user home init owner gated',
    system_prop_eq_inv and vim.tbl_contains(system_prop_eq_inv.trust_roots, home_a),
    true
  )

  local cli_g_inv = gradle.resolve_invocation({
    '-g',
    home_c,
    '-Dgradle.user.home=' .. home_a,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('CLI -g overrides -Dgradle.user.home', cli_g_inv and cli_g_inv.gradle_user_home.path, home_c)
  check(
    'CLI -g selected home script owner gated',
    cli_g_inv and vim.tbl_contains(cli_g_inv.trust_roots, home_c),
    true
  )

  vim.env.GRADLE_OPTS = '-Dgradle.user.home=' .. home_d
  local env_opts_inv = gradle.resolve_invocation({ 'build' }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('JVM options system property overrides env home', env_opts_inv and env_opts_inv.gradle_user_home.path, home_d)
  vim.env.GRADLE_OPTS = nil
  vim.env.GRADLE_USER_HOME = nil

  local denied_home = touch_dir(vim.fs.joinpath(tmp, 'gradle-denied-home'))
  write_file(vim.fs.joinpath(denied_home, 'init.d', 'denied.gradle'), { '// denied' })
  activation.save_trust({ projects = {} })
  activation.set_trust(root, true)
  activation.set_trust(denied_home, false)
  vim.env.GRADLE_USER_HOME = denied_home
  local denied_home_inv = gradle.resolve_invocation({ 'build' }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'denied GRADLE_USER_HOME included in invocation trust roots',
    denied_home_inv and vim.tbl_contains(denied_home_inv.trust_roots, denied_home),
    true
  )
  vim.env.GRADLE_USER_HOME = nil
  local denied_cli_inv = gradle.resolve_invocation({
    '-Dgradle.user.home=' .. denied_home,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'denied -Dgradle.user.home included in invocation trust roots',
    denied_cli_inv and vim.tbl_contains(denied_cli_inv.trust_roots, denied_home),
    true
  )
  local denied_separated_cli_inv = gradle.resolve_invocation({
    '-D',
    'gradle.user.home=' .. denied_home,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'denied separated -D gradle.user.home included in trust roots',
    denied_separated_cli_inv and vim.tbl_contains(denied_separated_cli_inv.trust_roots, denied_home),
    true
  )
  local denied_system_prop_inv = gradle.resolve_invocation({
    '--system-prop',
    'gradle.user.home=' .. denied_home,
    'build',
  }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'denied --system-prop gradle.user.home included in trust roots',
    denied_system_prop_inv and vim.tbl_contains(denied_system_prop_inv.trust_roots, denied_home),
    true
  )

  local symlink_home = touch_dir(vim.fs.joinpath(tmp, 'gradle-symlink-home'))
  local real_init_owner = touch_dir(vim.fs.joinpath(tmp, 'gradle-real-init-owner'))
  local real_init = vim.fs.joinpath(real_init_owner, 'real.gradle')
  write_file(real_init, { '// linked init' })
  vim.fn.mkdir(vim.fs.joinpath(symlink_home, 'init.d'), 'p')
  make_symlink(real_init, vim.fs.joinpath(symlink_home, 'init.d', 'linked.gradle'))
  vim.env.GRADLE_USER_HOME = symlink_home
  local linked_home_inv = gradle.resolve_invocation({ 'build' }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check(
    'linked user home init script real owner included',
    linked_home_inv and vim.tbl_contains(linked_home_inv.trust_roots, real_init_owner),
    true
  )
  vim.env.GRADLE_USER_HOME = nil
  activation.save_trust({ projects = {} })

  local relative, relative_err = gradle.resolve_invocation({
    '--project-dir=',
    'build',
  }, { project = root, cfg = cfg })
  check('empty project-dir selector rejected', relative, nil)
  check('empty project-dir error actionable', type(relative_err) == 'string' and relative_err:find('project%-dir') ~= nil, true)

  local competing, competing_err = gradle.resolve_invocation({ '-p', other, '-p', include_dir, 'build' }, {
    project = root,
    cfg = cfg,
  })
  check('competing Gradle project selectors rejected', competing, nil)
  check(
    'competing selector error mentions ambiguous',
    type(competing_err) == 'string' and competing_err:find('competing Gradle project selectors', 1, true) ~= nil,
    true
  )
  local incomplete, incomplete_err = gradle.resolve_invocation({ 'build', '-b' }, { project = root, cfg = cfg })
  check('incomplete selector rejected', incomplete, nil)
  check('incomplete selector error mentions incomplete', type(incomplete_err) == 'string' and incomplete_err:find('incomplete', 1, true) ~= nil, true)
  local after_dash, after_dash_err = gradle.resolve_invocation({ '--', '-p', other }, {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('double-dash invocation resolves', type(after_dash), 'table')
  check('double-dash args retained', after_dash_err, nil)
  check(
    'selector after -- not treated as project dir',
    after_dash and vim.tbl_contains(after_dash.trust_roots, other),
    false
  )
end

-- Module/reactor wrapper context -------------------------------------------

local function test_module_wrapper_context()
  local root_marker = vim.fs.joinpath(tmp, 'reactor-wrapper.log')
  local module_marker = vim.fs.joinpath(tmp, 'module-wrapper.log')
  local reactor = make_project('gradle-reactor-wrappers', {
    wrapper = true,
    wrapper_version = '8.8',
    build = { '' },
    settings = { "include 'app'" },
    marker = root_marker,
  })
  local app = vim.fs.joinpath(reactor, 'app')
  write_file(vim.fs.joinpath(app, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(app, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
  })
  write_executable(vim.fs.joinpath(app, 'gradlew'), make_wrapper_script(module_marker, {
    tasks_output = TASKS_OUTPUT,
  }))
  local module_file = vim.fs.joinpath(app, 'src', 'main', 'java', 'Main.java')
  write_file(module_file, { 'class Main {}' })

  local project = gradle.resolve_project(module_file)
  check('module project resolves reactor root', project and project.root, reactor)
  check('module project nearest build dir', project and project.nearest_build_dir, app)
  check('module project selects module wrapper', project and project.wrapper, vim.fs.joinpath(app, 'gradlew'))
  check('module project wrapper version parsed', project and project.wrapper_version, '8.3')

  local cfg = make_cfg()
  gradle.setup(cfg)
  activation.save_trust({ projects = {} })
  activation.set_trust(reactor, true)

  local inv, inv_err = gradle.resolve_invocation({ 'build' }, {
    source = module_file,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('module invocation resolves', type(inv), 'table')
  check('module invocation no error', inv_err, nil)
  check('module invocation uses module wrapper', inv and inv.executable, vim.fs.joinpath(app, 'gradlew'))
  check('module invocation wrapper version', inv and inv.wrapper_version, '8.3')
  check('module invocation JDK matches selected wrapper', inv and inv.java_home, jdk17)
  check('module invocation context source preserved', inv and inv.context_source, app)

  local metadata = inv and gradle.task_definition(inv).metadata.netbeans_lsp_gradle
  local allowed, guard_err, refreshed = gradle._prepare_task_start(metadata, cfg)
  check('module guard revalidation allowed', allowed, true)
  check('module guard revalidation no error', guard_err, nil)
  check('module guard keeps module wrapper', refreshed and refreshed.executable, vim.fs.joinpath(app, 'gradlew'))
  check('module guard keeps compatible JDK', refreshed and refreshed.java_home, jdk17)
  check('module guard keeps module context source', refreshed and refreshed.context_source, app)

  -- Current buffer in the module resolves the same wrapper/JDK context.
  local module_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(module_buf, module_file)
  vim.api.nvim_set_current_buf(module_buf)
  local buffer_inv = gradle.resolve_invocation({ 'build' }, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('module buffer invocation uses module wrapper', buffer_inv and buffer_inv.executable, vim.fs.joinpath(app, 'gradlew'))
  check('module buffer invocation JDK', buffer_inv and buffer_inv.java_home, jdk17)
  vim.api.nvim_buf_delete(module_buf, { force = true })

  local discovered
  local discovery_started = gradle.discover_tasks(module_file, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    discovered = { ok = ok, err = err, tasks = tasks }
  end)
  check('module discovery started', discovery_started, true)
  check(
    'module discovery completed',
    vim.wait(8000, function()
      return discovered ~= nil
    end, 25),
    true
  )
  check('module discovery succeeded', discovered and discovered.ok, true)
  local discovered_names = {}
  for _, task in ipairs(discovered and discovered.tasks or {}) do
    discovered_names[task.name] = true
  end
  check('module discovery parses module wrapper tasks', discovered_names.customTask, true)
  local module_text = read_text(module_marker) or ''
  check('module discovery invoked module wrapper', module_text:find('ARGS=tasks --all', 1, true) ~= nil, true)
  check('module discovery used wrapper-compatible JDK', module_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
  check('module discovery did not invoke reactor wrapper', vim.fn.filereadable(root_marker), 0)

  -- Concurrent reactor and module discovery must not join or share caches
  -- when their selected wrappers differ; equivalent module requests coalesce.
  local join_root_marker = vim.fs.joinpath(tmp, 'join-reactor-wrapper.log')
  local join_module_marker = vim.fs.joinpath(tmp, 'join-module-wrapper.log')
  local reactor_tasks_output = {
    '------------------------------------------------------------',
    "Tasks runnable from root project 'reactor'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Reactor build task',
    'rootTask - Reactor-only task',
  }
  local module_only_tasks_output = {
    '------------------------------------------------------------',
    "Tasks runnable from root project 'reactor'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Module build task',
    'moduleTask - Module-only task',
  }
  local join_reactor = make_project('gradle-join-reactor', {
    wrapper = true,
    wrapper_version = '8.8',
    build = { '' },
    settings = { "include 'app'" },
    marker = join_root_marker,
    tasks_output = reactor_tasks_output,
  })
  local join_app = vim.fs.joinpath(join_reactor, 'app')
  write_file(vim.fs.joinpath(join_app, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(join_app, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
  })
  write_executable(vim.fs.joinpath(join_app, 'gradlew'), make_wrapper_script(join_module_marker, {
    tasks_output = module_only_tasks_output,
    tasks_sleep = '0.25',
  }))
  local join_module_file = vim.fs.joinpath(join_app, 'src', 'main', 'java', 'Main.java')
  write_file(join_module_file, { 'class Main {}' })
  activation.save_trust({ projects = {} })
  activation.set_trust(join_reactor, true)

  local reactor_result
  local module_result
  local r_started = gradle.discover_tasks(join_reactor, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    reactor_result = { ok = ok, err = err, tasks = tasks }
  end)
  local m_started = gradle.discover_tasks(join_module_file, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    module_result = { ok = ok, err = err, tasks = tasks }
  end)
  check('reactor discovery started in parallel', r_started, true)
  check('module discovery started in parallel', m_started, true)
  check(
    'parallel reactor/module discovery both complete',
    vim.wait(8000, function()
      return reactor_result ~= nil and module_result ~= nil
    end, 25),
    true
  )
  check('parallel reactor discovery ok', reactor_result and reactor_result.ok, true)
  check('parallel module discovery ok', module_result and module_result.ok, true)
  local reactor_names = {}
  for _, task in ipairs(reactor_result and reactor_result.tasks or {}) do
    reactor_names[task.name] = true
  end
  local module_names = {}
  for _, task in ipairs(module_result and module_result.tasks or {}) do
    module_names[task.name] = true
  end
  check('reactor listing contains reactor task', reactor_names.rootTask, true)
  check('reactor listing omits module task', reactor_names.moduleTask, nil)
  check('module listing contains module task', module_names.moduleTask, true)
  check('module listing omits reactor task', module_names.rootTask, nil)
  local reactor_cache = gradle.tasks_for(gradle.resolve_project(join_reactor), {
    cfg = cfg,
    jdk_opts = jdk_opts,
  })
  local module_cache = gradle.tasks_for(gradle.resolve_project(join_module_file), {
    cfg = cfg,
    jdk_opts = jdk_opts,
  })
  local reactor_cache_names = {}
  for _, task in ipairs(reactor_cache) do
    reactor_cache_names[task.name] = true
  end
  local module_cache_names = {}
  for _, task in ipairs(module_cache) do
    module_cache_names[task.name] = true
  end
  check('reactor task cache keyed by reactor wrapper', reactor_cache_names.rootTask, true)
  check('reactor cache not polluted by module listing', reactor_cache_names.moduleTask, nil)
  check('module task cache keyed by module wrapper', module_cache_names.moduleTask, true)
  check('module cache not polluted by reactor listing', module_cache_names.rootTask, nil)
  check('both wrappers actually dispatched', read_text(join_root_marker):find('ARGS=tasks --all', 1, true) ~= nil
    and read_text(join_module_marker):find('ARGS=tasks --all', 1, true) ~= nil, true)

  -- Equivalent requests from the module root and a module file coalesce.
  vim.fn.delete(join_module_marker)
  local coalesce_results = 0
  local coalesce_ok = {}
  local c1 = gradle.discover_tasks(join_module_file, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok)
    coalesce_results = coalesce_results + 1
    coalesce_ok[#coalesce_ok + 1] = ok
  end)
  local c2 = gradle.discover_tasks(join_app, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok)
    coalesce_results = coalesce_results + 1
    coalesce_ok[#coalesce_ok + 1] = ok
  end)
  check('coalesced module discovery started', c1 and c2, true)
  check(
    'coalesced module discovery both callbacks complete',
    vim.wait(8000, function()
      return coalesce_results == 2
    end, 25),
    true
  )
  check('coalesced module discovery both succeed', vim.inspect(coalesce_ok), vim.inspect({ true, true }))
  local _, coalesced_spawns = (read_text(join_module_marker) or ''):gsub('ARGS=tasks %-%-all', '')
  check('equivalent module requests coalesce to one spawn', coalesced_spawns, 1)

  -- Cancelling the module discovery by context must not cancel the reactor one.
  local cancel_root_marker = vim.fs.joinpath(tmp, 'cancel-reactor-wrapper.log')
  local cancel_module_marker = vim.fs.joinpath(tmp, 'cancel-module-wrapper.log')
  local cancel_reactor = make_project('gradle-cancel-context-reactor', {
    wrapper = true,
    wrapper_version = '8.8',
    build = { '' },
    settings = { "include 'app'" },
    marker = cancel_root_marker,
    tasks_output = reactor_tasks_output,
    tasks_sleep = '0.4',
  })
  local cancel_app = vim.fs.joinpath(cancel_reactor, 'app')
  write_file(vim.fs.joinpath(cancel_app, 'build.gradle'), { '' })
  write_file(vim.fs.joinpath(cancel_app, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
  })
  write_executable(vim.fs.joinpath(cancel_app, 'gradlew'), make_wrapper_script(cancel_module_marker, {
    tasks_output = module_only_tasks_output,
    tasks_sleep = '5',
  }))
  local cancel_module_file = vim.fs.joinpath(cancel_app, 'src', 'main', 'java', 'Main.java')
  write_file(cancel_module_file, { 'class Main {}' })
  activation.set_trust(cancel_reactor, true)
  local cancel_reactor_result
  local cancel_module_states = {}
  gradle.discover_tasks(cancel_reactor, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    cancel_reactor_result = { ok = ok, err = err, tasks = tasks }
  end)
  gradle.discover_tasks(cancel_module_file, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err)
    cancel_module_states[#cancel_module_states + 1] = { ok = ok, err = err }
  end)
  local both_spawned = vim.wait(2000, function()
    return read_text(cancel_root_marker) ~= nil and read_text(cancel_module_marker) ~= nil
  end, 10)
  check('context cancellation fixture both wrappers spawned', both_spawned, true)
  check('cancel module context returns true', gradle.cancel_discovery(cancel_module_file), true)
  check('cancel module context settles module callback', #cancel_module_states, 1)
  check('cancel module context callback cancelled', cancel_module_states[1] and cancel_module_states[1].err, 'cancelled')
  check(
    'reactor discovery survives module cancellation',
    vim.wait(5000, function()
      return cancel_reactor_result ~= nil
    end, 25),
    true
  )
  check('reactor discovery succeeds after module cancel', cancel_reactor_result and cancel_reactor_result.ok, true)
  activation.save_trust({ projects = {} })
end

-- Trust gating and revalidation ---------------------------------------------

local function test_trust_gating()
  local marker = vim.fs.joinpath(tmp, 'trust-wrapper.log')
  local root = make_project('gradle-trust', { marker = marker })
  local cfg = make_cfg()
  activation.save_trust({ projects = {} })
  gradle.setup(cfg)
  local saved_new_task = overseer_stub.new_task
  local new_task_count = 0
  overseer_stub.new_task = function(defn)
    new_task_count = new_task_count + 1
    return saved_new_task(defn)
  end

  local task, err = gradle.run_task('build', {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('unknown headless Gradle run refused', task, nil)
  check('unknown headless Gradle run error', type(err), 'string')
  check('unknown headless Gradle run created no task', new_task_count, 0)
  check('unknown headless Gradle run never spawned', vim.fn.filereadable(marker), 0)

  -- Untrusted discovery, cache lookup, and guard resolution must not execute
  -- project-supplied JDK binaries (including version probes for release-less
  -- fixtures).
  local probe_root = make_project('gradle-trust-probe', {
    marker = vim.fs.joinpath(tmp, 'probe-wrapper.log'),
    build = { '' },
  })
  local probe_marker = vim.fs.joinpath(tmp, 'trust-probe-java-ran')
  write_executable(vim.fs.joinpath(probe_root, 'jdk', 'bin', 'java'), {
    '#!/bin/sh',
    "printf 'probed\n' >> '" .. probe_marker .. "'",
    'echo \'openjdk version "17.0.1"\' >&2',
    'exit 0',
  })
  local probe_callback_marker = vim.fs.joinpath(tmp, 'trust-probe-resolver-called')
  local probe_cfg = make_cfg({
    gradle_jdk = function(root)
      vim.fn.mkdir(vim.fs.dirname(probe_callback_marker), 'p')
      vim.fn.writefile({ 'called' }, probe_callback_marker)
      return root .. '/jdk'
    end,
  })
  activation.save_trust({ projects = {} })
  activation.set_trust(probe_root, false)
  local probe_discover_state
  gradle.discover_tasks(probe_root, {
    cfg = probe_cfg,
    ensure_jdk = false,
  }, function(ok, discover_err)
    probe_discover_state = { ok = ok, err = discover_err }
  end)
  check('denied probe project discovery refused', probe_discover_state and probe_discover_state.ok, false)
  check('denied discovery does not probe project JDK', vim.fn.filereadable(probe_marker), 0)
  check('denied discovery does not invoke gradle_jdk callback', vim.fn.filereadable(probe_callback_marker), 0)
  local probe_tasks = gradle.tasks_for(gradle.resolve_project(probe_root), { cfg = probe_cfg })
  check('denied tasks_for falls back to standard tasks', probe_tasks[1] and probe_tasks[1].name, 'build')
  check('denied tasks_for does not probe project JDK', vim.fn.filereadable(probe_marker), 0)
  check('denied tasks_for does not invoke gradle_jdk callback', vim.fn.filereadable(probe_callback_marker), 0)
  local probe_allowed, probe_guard_err = gradle._prepare_task_start({
    args = { 'help' },
    root = probe_root,
    context_root = probe_root,
    context_source = probe_root,
    base_cwd = probe_root,
    cwd = probe_root,
  }, probe_cfg)
  check('denied guard blocks task start', probe_allowed, false)
  check(
    'denied guard error mentions trust',
    type(probe_guard_err) == 'string' and probe_guard_err:find('not trusted', 1, true) ~= nil,
    true
  )
  check('denied guard does not probe project JDK', vim.fn.filereadable(probe_marker), 0)
  check('denied guard does not invoke gradle_jdk callback', vim.fn.filereadable(probe_callback_marker), 0)
  activation.save_trust({ projects = {} })

  -- Untrusted tasks must not trigger automatic JDK provisioning before denial.
  local installer = require('netbeans_lsp.installer')
  local saved_ensure_jdk = installer.ensure_jdk
  local ensure_calls = 0
  installer.ensure_jdk = function()
    ensure_calls = ensure_calls + 1
    return nil, 'must not install'
  end
  local auto_cfg = make_cfg({
    auto_install = true,
    jdk = { scan_system = false, toolchains = false, auto_install = true },
  })
  local untrusted_auto_task = gradle.run_task('build', {
    project = root,
    cfg = auto_cfg,
    ensure_jdk = true,
  })
  check('untrusted auto-provision run refused', untrusted_auto_task, nil)
  check('untrusted run does not provision JDK before trust', ensure_calls, 0)
  local untrusted_auto_discover_state
  gradle.discover_tasks(root, {
    cfg = auto_cfg,
    ensure_jdk = true,
  }, function(ok, discover_err)
    untrusted_auto_discover_state = { ok = ok, err = discover_err }
  end)
  check('untrusted auto-provision discovery refused', untrusted_auto_discover_state and untrusted_auto_discover_state.ok, false)
  check('untrusted discovery does not provision JDK before trust', ensure_calls, 0)
  installer.ensure_jdk = saved_ensure_jdk

  activation.set_trust(root, false)
  local denied_task, denied_err = gradle.run_task('build', {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('explicitly denied Gradle run refused', denied_task, nil)
  check('explicitly denied Gradle run error', type(denied_err), 'string')
  check('explicitly denied Gradle run created no task', new_task_count, 0)
  check('explicitly denied Gradle run never spawned', vim.fn.filereadable(marker), 0)

  activation.set_trust(root, true)
  local trusted_task = gradle.run_task('build', {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('trusted Gradle run creates task', type(trusted_task), 'table')
  check('trusted Gradle run starts task', trusted_task and trusted_task.started, true)
  check('task definition wrapper executable', trusted_task and trusted_task.defn.cmd[1], vim.fs.joinpath(root, 'gradlew'))
  check('task definition env JAVA_HOME', trusted_task and trusted_task.defn.env.JAVA_HOME, jdk17)
  check('task definition args', trusted_task and vim.inspect(trusted_task.defn.args), vim.inspect({ 'build' }))
  check('task definition metadata args', trusted_task and vim.inspect(trusted_task.metadata.netbeans_lsp_gradle.args), vim.inspect({ 'build' }))
  check('task cancel API works', gradle.cancel_task(trusted_task), true)
  check('task status canceled', trusted_task and trusted_task.status, 'CANCELED')
  check('task output open API works', gradle.open_output(trusted_task, 'vertical'), true)
  check('task output direction recorded', trusted_task and trusted_task.opened, 'vertical')
  check('show_tasks uses Overseer toggle', gradle.show_tasks(), true)
  check('show_tasks toggle invoked', overseer_stub.toggle_calls >= 1, true)

  -- Trust is revalidated immediately before the Overseer task starts.
  local meta = trusted_task and trusted_task.metadata.netbeans_lsp_gradle
  activation.set_trust(root, false)
  local allowed, blocked_err = gradle._prepare_task_start(meta, cfg)
  check('guard blocks revoked trust', allowed, false)
  check(
    'guard revocation error mentions trust',
    type(blocked_err) == 'string' and blocked_err:find('not trusted', 1, true) ~= nil,
    true
  )
  activation.set_trust(root, true)
  local allowed_again, allowed_err, revalidated = gradle._prepare_task_start(meta, cfg)
  check('guard allows trusted task', allowed_again, true)
  check('guard no error for trusted task', allowed_err, nil)
  check('guard re-resolves invocation', revalidated and revalidated.executable, vim.fs.joinpath(root, 'gradlew'))

  -- A wrapper symlink retargeted after task creation is revalidated.
  local symlink_project = make_project('gradle-guard-symlink', { wrapper = false })
  local wrapper_a_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-guard-wrapper-a'))
  local wrapper_a = vim.fs.joinpath(wrapper_a_dir, 'gradlew')
  write_executable(wrapper_a, make_wrapper_script(vim.fs.joinpath(tmp, 'guard-symlink-a.log')))
  local wrapper_link = vim.fs.joinpath(symlink_project, 'gradlew')
  make_symlink(wrapper_a, wrapper_link)
  activation.set_trust(symlink_project, true)
  activation.set_trust(wrapper_a_dir, true)
  local sym_task = gradle.run_task('build', {
    project = symlink_project,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('symlink task starts initially', type(sym_task), 'table')
  local wrapper_b_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-guard-wrapper-b'))
  local wrapper_b = vim.fs.joinpath(wrapper_b_dir, 'gradlew')
  write_executable(wrapper_b, make_wrapper_script(vim.fs.joinpath(tmp, 'guard-symlink-b.log')))
  activation.set_trust(wrapper_b_dir, false)
  vim.fn.delete(wrapper_link)
  make_symlink(wrapper_b, wrapper_link)
  local sym_allowed, sym_err = gradle._prepare_task_start(sym_task.metadata.netbeans_lsp_gradle, cfg)
  check('guard blocks retargeted untrusted wrapper symlink', sym_allowed, false)
  check(
    'guard symlink error mentions untrusted root',
    type(sym_err) == 'string' and sym_err:find('not trusted', 1, true) ~= nil,
    true
  )

  -- Interactive prompt: accept then revoke before scheduled continuation.
  local saved_ui_select = vim.ui.select
  local saved_list_uis = vim.api.nvim_list_uis
  local saved_set_trust = activation.set_trust
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  local prompts = {}
  vim.ui.select = function(_, _, callback)
    prompts[#prompts + 1] = callback
  end
  activation.save_trust({ projects = {} })
  local prompt_states = {}
  local prompt_task = gradle.run_task('build', {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
    callback = function(state)
      prompt_states[#prompt_states + 1] = state
    end,
  })
  check('trust prompt pending return', prompt_task, true)
  check('trust prompt shown once', #prompts, 1)
  prompts[1](activation.TRUST_ACCEPT)
  activation.set_trust(root, false)
  local prompt_failed = vim.wait(1000, function()
    return vim.tbl_contains(prompt_states, 'FAILED')
  end, 10)
  check('accept-then-revoke callback failed', prompt_failed, true)
  check('accept-then-revoke never started task', vim.tbl_contains(prompt_states, 'STARTED'), false)
  check('accept-then-revoke decision revoked', activation.get_decision(root, cfg), false)

  -- Cancelling a pending discovery prompt must not invoke the gradle_jdk
  -- resolver callback before approval.
  local cancel_cb_marker = vim.fs.joinpath(tmp, 'pending-cancel-gradle-jdk-called')
  local cancel_cb_root = make_project('gradle-pending-cancel-resolver', {
    wrapper_version = '8.3',
    marker = vim.fs.joinpath(tmp, 'pending-cancel-resolver-wrapper.log'),
  })
  local cancel_cb_cfg = make_cfg({
    gradle_jdk = function(root)
      vim.fn.mkdir(vim.fs.dirname(cancel_cb_marker), 'p')
      vim.fn.writefile({ 'called' }, cancel_cb_marker)
      return jdk17
    end,
  })
  activation.save_trust({ projects = {} })
  prompts = {}
  local cancel_cb_states = {}
  local cancel_cb_started = gradle.discover_tasks(cancel_cb_root, {
    cfg = cancel_cb_cfg,
    ensure_jdk = false,
  }, function(ok, err)
    cancel_cb_states[#cancel_cb_states + 1] = { ok = ok, err = err }
  end)
  check('pending cancel callback fixture started', cancel_cb_started, true)
  check('pending cancel callback trust prompt held', #prompts, 1)
  check('pending cancel callback resolver not called yet', vim.fn.filereadable(cancel_cb_marker), 0)
  check('pending cancel callback cancel succeeds', gradle.cancel_discovery(cancel_cb_root), true)
  check('pending cancel callback settles once', #cancel_cb_states, 1)
  check('pending cancel callback settled cancelled', cancel_cb_states[1] and cancel_cb_states[1].err, 'cancelled')
  check('pending cancel callback still never invoked resolver', vim.fn.filereadable(cancel_cb_marker), 0)
  prompts[1](activation.TRUST_ACCEPT)
  vim.wait(150, function()
    return false
  end, 20)
  check('pending cancel callback settled once after prompt approval', #cancel_cb_states, 1)
  check('pending cancel callback resolver still not invoked', vim.fn.filereadable(cancel_cb_marker), 0)

  -- Multi-root trust prompts revalidate every root before dispatch.
  -- Multi-root trust prompts revalidate every root before dispatch.
  local multi_project = make_project('gradle-multi-prompt', { wrapper = false })
  local multi_wrapper_dir = touch_dir(vim.fs.joinpath(tmp, 'gradle-multi-prompt-wrapper'))
  local multi_wrapper = vim.fs.joinpath(multi_wrapper_dir, 'gradlew')
  write_executable(multi_wrapper, make_wrapper_script(vim.fs.joinpath(tmp, 'multi-prompt.log')))
  make_symlink(multi_wrapper, vim.fs.joinpath(multi_project, 'gradlew'))
  activation.save_trust({ projects = {} })
  prompts = {}
  prompt_states = {}
  local multi_pending = gradle.run_task('build', {
    project = multi_project,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
    callback = function(state)
      prompt_states[#prompt_states + 1] = state
    end,
  })
  check('multi-root Gradle prompt pending', multi_pending, true)
  check('multi-root Gradle first prompt shown', #prompts, 1)
  prompts[1](activation.TRUST_ACCEPT)
  local second_prompt_ready = vim.wait(1000, function()
    return #prompts >= 2
  end, 10)
  check('multi-root Gradle second prompt shown', second_prompt_ready, true)
  check('multi-root Gradle prompts both roots', #prompts, 2)
  prompts[2](activation.TRUST_ACCEPT)
  activation.set_trust(multi_project, false)
  local multi_failed = vim.wait(1000, function()
    return vim.tbl_contains(prompt_states, 'FAILED')
  end, 10)
  check('multi-root Gradle revoked prompt failed', multi_failed, true)
  check('multi-root Gradle revoked prompt never started', vim.tbl_contains(prompt_states, 'STARTED'), false)
  check('multi-root Gradle revoked decision saved', activation.get_decision(multi_project, cfg), false)

  -- Trust-store write failure must not authorize dispatch.
  activation.save_trust({ projects = {} })
  prompts = {}
  prompt_states = {}
  activation.set_trust = function()
    return nil, 'ENOSPC: trust write failed'
  end
  local write_pending = gradle.run_task('build', {
    project = root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
    callback = function(state)
      prompt_states[#prompt_states + 1] = state
    end,
  })
  check('trust-store failure prompt pending', write_pending, true)
  check('trust-store failure prompt shown', #prompts, 1)
  prompts[1](activation.TRUST_ACCEPT)
  activation.set_trust = saved_set_trust
  local write_failed = vim.wait(1000, function()
    return vim.tbl_contains(prompt_states, 'FAILED')
  end, 10)
  check('trust-store failure callback failed', write_failed, true)
  check('trust-store failure never started task', vim.tbl_contains(prompt_states, 'STARTED'), false)
  check('trust-store failure leaves no decision', activation.get_decision(root, cfg), nil)

  vim.ui.select = saved_ui_select
  vim.api.nvim_list_uis = saved_list_uis
  activation.set_trust = saved_set_trust
  activation.save_trust({ projects = {} })
  overseer_stub.new_task = saved_new_task
end

-- Discovery, parsing, caching, cancellation ---------------------------------

local function test_task_discovery()
  local parsed = gradle.parse_tasks(table.concat(TASKS_OUTPUT, '\n'))
  local by_name = {}
  for _, task in ipairs(parsed) do
    by_name[task.name] = task
  end
  check('parse_tasks includes run', by_name.run ~= nil, true)
  check('parse_tasks run group', by_name.run and by_name.run.group, 'Application tasks')
  check('parse_tasks run description', by_name.run and by_name.run.description, 'Runs this project as a JVM application')
  check('parse_tasks build present', by_name.build ~= nil, true)
  check('parse_tasks customTask present', by_name.customTask ~= nil, true)
  check('parse_tasks customTask description', by_name.customTask and by_name.customTask.description, 'Runs a custom workflow')
  check('parse_tasks subproject task present', by_name['app:customTask'] ~= nil, true)
  check('parse_tasks subproject task has no description', by_name['app:customTask'] and by_name['app:customTask'].description, nil)
  check('parse_tasks rules header not a task', by_name.Rules, nil)
  check('parse_tasks rules pattern not a task', by_name.Pattern, nil)

  local marker = vim.fs.joinpath(tmp, 'discover-wrapper.log')
  local root = make_project('gradle-discover', {
    marker = marker,
    tasks_output = TASKS_OUTPUT,
    wrapper_version = '8.3',
  })
  local cfg = make_cfg({ gradle_jdk = jdk17 })
  activation.save_trust({ projects = {} })
  gradle.setup(cfg)

  -- Untrusted discovery never spawns the wrapper.
  local untrusted_done, untrusted_ok, untrusted_err
  local untrusted_started = gradle.discover_tasks(root, { cfg = cfg, jdk_opts = jdk_opts, ensure_jdk = false }, function(ok, err)
    untrusted_done = true
    untrusted_ok = ok
    untrusted_err = err
  end)
  check('untrusted discovery refused', untrusted_started, false)
  check('untrusted discovery callback failed', untrusted_ok, false)
  check('untrusted discovery has error', type(untrusted_err), 'string')
  check('untrusted discovery never spawned wrapper', vim.fn.filereadable(marker), 0)

  activation.set_trust(root, true)
  local discover_result
  local discover_started = gradle.discover_tasks(root, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err, tasks, output)
    discover_result = { ok = ok, err = err, tasks = tasks, output = output }
  end)
  check('trusted discovery started', discover_started, true)
  check(
    'trusted discovery finishes',
    vim.wait(8000, function()
      return discover_result ~= nil
    end, 25),
    true
  )
  check('trusted discovery success', discover_result and discover_result.ok, true)
  check('trusted discovery no error', discover_result and discover_result.err, nil)
  check('trusted discovery tasks parsed', discover_result and discover_result.tasks and #discover_result.tasks, #parsed)
  local discover_tasks = {}
  for _, task in ipairs(discover_result and discover_result.tasks or {}) do
    discover_tasks[task.name] = true
  end
  check('trusted discovery includes customTask', discover_tasks.customTask, true)
  check('trusted discovery output returned', type(discover_result and discover_result.output), 'string')
  local marker_text = read_text(marker) or ''
  check('discovery runs tasks --all', marker_text:find('ARGS=tasks --all', 1, true) ~= nil, true)
  check('discovery runs with resolved JDK', marker_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
  check('discovery runs in project cwd', marker_text:find('PWD=' .. root, 1, true) ~= nil, true)
  check('global JAVA_HOME unchanged after discovery', vim.env.JAVA_HOME, jdk21)

  local project = gradle.resolve_project(root)
  local tasks_for = gradle.tasks_for(project)
  local task_names = {}
  for _, task in ipairs(tasks_for) do
    task_names[task.name] = task
  end
  check('cached tasks include customTask', task_names.customTask ~= nil, true)
  check('cached tasks include build', task_names.build ~= nil, true)

  -- Template provider exposes discovered tasks automatically and gates trust.
  local provider = registered_providers[1]
  check('overseer provider registered', type(provider), 'table')
  local templates = provider.generator({ dir = root })
  check('provider returns template definitions', type(templates), 'table')
  local template_names = {}
  for _, template in ipairs(templates or {}) do
    template_names[template.name] = template
  end
  check('provider exposes standard build task', template_names['Gradle build'] ~= nil, true)
  check('provider exposes discovered custom task', template_names['Gradle customTask'] ~= nil, true)
  check('discovered template description', template_names['Gradle customTask'] and template_names['Gradle customTask'].desc, 'Runs a custom workflow')
  check('discovered template alias', template_names['Gradle customTask'] and vim.tbl_contains(template_names['Gradle customTask'].aliases, 'gradle customTask'), true)
  check('template condition includes project root', template_names['Gradle build'] and vim.tbl_contains(template_names['Gradle build'].condition.dir, root), true)
  check('template tags build', template_names['Gradle build'] and vim.inspect(template_names['Gradle build'].tags), vim.inspect({ 'BUILD' }))
  check('template tags test', template_names['Gradle test'] and vim.inspect(template_names['Gradle test'].tags), vim.inspect({ 'TEST' }))
  check('template tags run', template_names['Gradle run'] and vim.inspect(template_names['Gradle run'].tags), vim.inspect({ 'RUN' }))
  check('template tags clean', template_names['Gradle clean'] and vim.inspect(template_names['Gradle clean'].tags), vim.inspect({ 'CLEAN' }))

  activation.set_trust(root, false)
  local provider_untrusted = provider.generator({ dir = root })
  check('provider refuses untrusted project', type(provider_untrusted), 'string')
  check(
    'provider untrusted message mentions trust',
    type(provider_untrusted) == 'string' and provider_untrusted:find('not trusted', 1, true) ~= nil,
    true
  )
  activation.set_trust(root, true)

  -- Template builder and guard revalidation.
  local template_cfg = make_cfg({ gradle_jdk = jdk17 })
  gradle.setup(template_cfg)
  local custom_template = template_names['Gradle customTask']
  local custom_def = custom_template and custom_template.builder()
  check('template builder returns task definition', type(custom_def), 'table')
  check('template builder metadata custom args', custom_def and vim.inspect(custom_def.metadata.netbeans_lsp_gradle.args), vim.inspect({ 'customTask' }))
  check('template builder uses guard component', custom_def and vim.tbl_contains(custom_def.components, 'netbeans_lsp_gradle_guard'), true)
  check('template builder resolves command', custom_def and custom_def.cmd[1], vim.fs.joinpath(root, 'gradlew'))
  activation.set_trust(root, false)
  local blocked_def = custom_template and custom_template.builder()
  check(
    'template builder blocks revoked trust',
    blocked_def and blocked_def.metadata.netbeans_lsp_gradle.blocked_error ~= nil,
    true
  )
  activation.set_trust(root, true)
  gradle.setup(cfg)

  -- Cache invalidates when a build file changes.
  write_file(vim.fs.joinpath(root, 'build.gradle'), {
    'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }',
    '// changed',
  })
  local invalidated = gradle.tasks_for(gradle.resolve_project(root))
  local invalidated_names = {}
  for _, task in ipairs(invalidated) do
    invalidated_names[task.name] = true
  end
  check('cache invalidates after build file change', invalidated_names.customTask, nil)
  check('standard tasks remain after cache invalidation', invalidated_names.build, true)

  -- Concurrent discovery requests for one root join one wrapper process.
  local join_marker = vim.fs.joinpath(tmp, 'discover-join.log')
  local join_root = make_project('gradle-discover-join', {
    marker = join_marker,
    tasks_output = TASKS_OUTPUT,
    tasks_sleep = '0.3',
  })
  activation.set_trust(join_root, true)
  local join_results = 0
  local join_oks = {}
  local j1 = gradle.discover_tasks(join_root, { cfg = cfg, jdk_opts = jdk_opts, ensure_jdk = false }, function(ok)
    join_results = join_results + 1
    join_oks[#join_oks + 1] = ok
  end)
  local j2 = gradle.discover_tasks(join_root, { cfg = cfg, jdk_opts = jdk_opts, ensure_jdk = false }, function(ok)
    join_results = join_results + 1
    join_oks[#join_oks + 1] = ok
  end)
  check('first joined discovery started', j1, true)
  check('second joined discovery started', j2, true)
  check(
    'joined discovery callbacks both finish',
    vim.wait(8000, function()
      return join_results == 2
    end, 25),
    true
  )
  check('joined discovery both succeeded', vim.inspect(join_oks), vim.inspect({ true, true }))
  local join_text = read_text(join_marker) or ''
  local _, spawn_count = join_text:gsub('ARGS=tasks %-%-all', '')
  check('joined discovery spawned once', spawn_count, 1)

  -- Discovery failure reports exit error and does not cache tasks.
  local fail_root = touch_dir(vim.fs.joinpath(tmp, 'gradle-discover-fail'))
  write_file(vim.fs.joinpath(fail_root, 'settings.gradle'), { '' })
  write_file(vim.fs.joinpath(fail_root, 'build.gradle'), { '' })
  write_executable(vim.fs.joinpath(fail_root, 'gradlew'), {
    '#!/bin/sh',
    'echo "wrapper failed badly" >&2',
    'exit 3',
  })
  activation.set_trust(fail_root, true)
  local fail_result
  gradle.discover_tasks(fail_root, { cfg = cfg, jdk_opts = jdk_opts, ensure_jdk = false }, function(ok, err)
    fail_result = { ok = ok, err = err }
  end)
  check(
    'failed discovery finishes',
    vim.wait(5000, function()
      return fail_result ~= nil
    end, 25),
    true
  )
  check('failed discovery ok=false', fail_result and fail_result.ok, false)
  check(
    'failed discovery error has exit and detail',
    fail_result and fail_result.err and fail_result.err:find('exit 3', 1, true) ~= nil
      and fail_result.err:find('wrapper failed badly', 1, true) ~= nil,
    true
  )
  local fail_project = gradle.resolve_project(fail_root)
  check('failed discovery does not populate custom cache', gradle.tasks_for(fail_project)[1].name, 'build')

  -- Discovery cancellation kills the process and calls callbacks once.
  local cancel_marker = vim.fs.joinpath(tmp, 'discover-cancel.log')
  local cancel_root = make_project('gradle-discover-cancel', {
    marker = cancel_marker,
    slow_tasks = true,
  })
  activation.set_trust(cancel_root, true)
  local cancel_states = {}
  local cancel_started = gradle.discover_tasks(cancel_root, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err)
    cancel_states[#cancel_states + 1] = { ok = ok, err = err }
  end)
  check('slow discovery started', cancel_started, true)
  local spawned = vim.wait(2000, function()
    return read_text(cancel_marker) ~= nil
  end, 10)
  check('slow discovery spawned wrapper', spawned, true)
  check('slow discovery cancellation returns true', gradle.cancel_discovery(cancel_root), true)
  check('slow discovery callback called once', #cancel_states, 1)
  check('slow discovery callback cancelled', cancel_states[1] and cancel_states[1].err, 'cancelled')
  vim.wait(150, function()
    return false
  end, 20)
  check('slow discovery callback still called once', #cancel_states, 1)
  check('slow discovery second cancel false', gradle.cancel_discovery(cancel_root), false)

  -- Overlapping discovery across setup changes must use distinct runtime/config
  -- identity keys, and an older generation must not repopulate the newer cache.
  local overlap_marker = vim.fs.joinpath(tmp, 'discover-overlap.log')
  local overlap_root = make_project('gradle-discover-overlap', {
    marker = overlap_marker,
    wrapper_version = '8.3',
  })
  local jdk17_out = {
    '------------------------------------------------------------',
    "Tasks runnable from root project 'overlap'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Assembles and tests this project.',
    'jdk17Task - Listing from Java 17',
  }
  local jdk21_out = {
    '------------------------------------------------------------',
    "Tasks runnable from root project 'overlap'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Assembles and tests this project.',
    'jdk21Task - Listing from Java 21',
  }
  local overlap_script = {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$*\" >> '" .. overlap_marker .. "'",
    'case "$*" in',
    '  *tasks*)',
    '    case "$JAVA_HOME" in',
    "      *gradle-jdk17*) sleep 0.6; cat <<'OUT17'",
  }
  vim.list_extend(overlap_script, jdk17_out)
  vim.list_extend(overlap_script, {
    'OUT17',
    '        ;;',
    "      *gradle-jdk21*) sleep 0.1; cat <<'OUT21'",
  })
  vim.list_extend(overlap_script, jdk21_out)
  vim.list_extend(overlap_script, {
    'OUT21',
    '        ;;',
    '    esac',
    '    exit 0',
    '    ;;',
    'esac',
    'exit 0',
  })
  write_executable(vim.fs.joinpath(overlap_root, 'gradlew'), overlap_script)
  local cfg17 = make_cfg({ gradle_jdk = jdk17 })
  local cfg21 = make_cfg({ gradle_jdk = jdk21 })
  activation.save_trust({ projects = {} })
  activation.set_trust(overlap_root, true)
  gradle.setup(cfg17)
  local overlap_first
  local overlap_second
  local first_started = gradle.discover_tasks(overlap_root, {
    cfg = cfg17,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    overlap_first = { ok = ok, err = err, tasks = tasks }
  end)
  check('overlap first discovery started', first_started, true)
  local first_spawned = vim.wait(2000, function()
    return read_text(overlap_marker) ~= nil
  end, 10)
  check('overlap first discovery spawned', first_spawned, true)
  gradle.setup(cfg21)
  local cfg21_inv = gradle.resolve_invocation({ 'help' }, {
    project = overlap_root,
    cfg = cfg21,
    ensure_jdk = false,
  })
  check('reconfigured invocation resolves Java 21', cfg21_inv and cfg21_inv.java_home, jdk21)
  local second_started = gradle.discover_tasks(overlap_root, {
    cfg = cfg21,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    overlap_second = { ok = ok, err = err, tasks = tasks }
  end)
  check('overlap second discovery started separately', second_started, true)
  check(
    'overlap discoveries both complete',
    vim.wait(8000, function()
      return overlap_first ~= nil and overlap_second ~= nil
    end, 25),
    true
  )
  check('overlap first discovery ok', overlap_first and overlap_first.ok, true)
  check('overlap second discovery ok', overlap_second and overlap_second.ok, true)
  local first_names = {}
  for _, task in ipairs(overlap_first and overlap_first.tasks or {}) do
    first_names[task.name] = true
  end
  local second_names = {}
  for _, task in ipairs(overlap_second and overlap_second.tasks or {}) do
    second_names[task.name] = true
  end
  check('overlap first listing is Java 17', first_names.jdk17Task, true)
  check('overlap first listing omits Java 21 task', first_names.jdk21Task, nil)
  check('overlap second listing is Java 21', second_names.jdk21Task, true)
  check('overlap second listing omits Java 17 task', second_names.jdk17Task, nil)
  local overlap_marker_text = read_text(overlap_marker) or ''
  local _, spawn_lines = overlap_marker_text:gsub('ARGS=tasks %-%-all', '')
  check('overlap spawned separate discovery processes', spawn_lines, 2)
  check('overlap Java 17 runtime spawned', overlap_marker_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
  check('overlap Java 21 runtime spawned', overlap_marker_text:find('JAVA_HOME=' .. jdk21, 1, true) ~= nil, true)
  -- Let the older-generation job finish after the newer one; it must not
  -- repopulate the cache for the active Java 21 configuration.
  vim.wait(1000, function()
    return false
  end, 20)
  local overlap_project = gradle.resolve_project(overlap_root)
  local overlap_cached = gradle.tasks_for(overlap_project)
  local overlap_cached_names = {}
  for _, task in ipairs(overlap_cached) do
    overlap_cached_names[task.name] = true
  end
  check('overlap tasks_for serves Java 21 listing', overlap_cached_names.jdk21Task, true)
  check('overlap older generation did not repopulate cache', overlap_cached_names.jdk17Task, nil)
  gradle.setup(cfg)

  -- Same-generation dynamic gradle_jdk changes must not reuse a stale cache
  -- listing whose runtime identity differs.
  local dynamic_marker = vim.fs.joinpath(tmp, 'discover-dynamic-jdk.log')
  local dynamic_root = make_project('gradle-discover-dynamic-jdk', {
    marker = dynamic_marker,
    wrapper_version = '8.3',
  })
  local dynamic_script = {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$*\" >> '" .. dynamic_marker .. "'",
    'case "$*" in',
    '  *tasks*)',
    '    case "$JAVA_HOME" in',
    '      *gradle-jdk17*)',
    "        cat <<'OUTDYN17'",
    '------------------------------------------------------------',
    "Tasks runnable from root project 'dynamic'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Assembles and tests this project.',
    'java17Only - Dynamic JDK 17 listing',
    'OUTDYN17',
    '        ;;',
    '      *gradle-jdk21*)',
    "        cat <<'OUTDYN21'",
    '------------------------------------------------------------',
    "Tasks runnable from root project 'dynamic'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Assembles and tests this project.',
    'java21Only - Dynamic JDK 21 listing',
    'OUTDYN21',
    '        ;;',
    '    esac',
    '    exit 0',
    '    ;;',
    'esac',
    'exit 0',
  }
  write_executable(vim.fs.joinpath(dynamic_root, 'gradlew'), dynamic_script)
  local dynamic_choice = jdk17
  local dynamic_cfg = make_cfg({
    gradle_jdk = function()
      return dynamic_choice
    end,
  })
  activation.save_trust({ projects = {} })
  activation.set_trust(dynamic_root, true)
  gradle.setup(dynamic_cfg)
  local dynamic_discovered
  gradle.discover_tasks(dynamic_root, {
    cfg = dynamic_cfg,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    dynamic_discovered = { ok = ok, err = err, tasks = tasks }
  end)
  check(
    'dynamic JDK discovery completes',
    vim.wait(8000, function()
      return dynamic_discovered ~= nil
    end, 25),
    true
  )
  check('dynamic JDK discovery ok', dynamic_discovered and dynamic_discovered.ok, true)
  local dynamic_project = gradle.resolve_project(dynamic_root)
  local function task_set(tasks)
    local map = {}
    for _, task in ipairs(tasks or {}) do
      map[task.name] = true
    end
    return map
  end
  local first_cache = task_set(gradle.tasks_for(dynamic_project))
  check('dynamic JDK initial tasks_for serves Java 17 cache', first_cache.java17Only, true)
  dynamic_choice = jdk21
  local dynamic_inv = gradle.resolve_invocation({ 'help' }, {
    project = dynamic_root,
    cfg = dynamic_cfg,
    ensure_jdk = false,
  })
  check('dynamic gradle_jdk live resolver returns Java 21', dynamic_inv and dynamic_inv.java_home, jdk21)
  local second_cache = task_set(gradle.tasks_for(dynamic_project))
  check('dynamic JDK stale Java 17 cache not reused', second_cache.java17Only, nil)
  check('dynamic JDK cache miss falls back to standard tasks', second_cache.build, true)
  gradle.setup(cfg)

  -- Distinct per-request jdk_opts under one setup must not coalesce before
  -- trust/runtime resolution; equivalent requests still coalesce after trust.
  local opts17 = {
    dirs = { jdk17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  }
  local opts21 = {
    dirs = { jdk21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  }
  local per_req_marker = vim.fs.joinpath(tmp, 'discover-per-request-jdk.log')
  local per_req_root = make_project('gradle-discover-per-request-jdk', {
    marker = per_req_marker,
    wrapper_version = '8.5',
  })
  local per_req_script = {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$*\" >> '" .. per_req_marker .. "'",
    'case "$*" in',
    '  *tasks*)',
    '    sleep 0.2',
    '    case "$JAVA_HOME" in',
    '      *gradle-jdk17*)',
    "        cat <<'OUTREQ17'",
    '------------------------------------------------------------',
    "Tasks runnable from root project 'per-request'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Build task',
    'perRequest17 - Listing for Java 17 opts',
    'OUTREQ17',
    '        ;;',
    '      *gradle-jdk21*)',
    "        cat <<'OUTREQ21'",
    '------------------------------------------------------------',
    "Tasks runnable from root project 'per-request'",
    '------------------------------------------------------------',
    '',
    'Build tasks',
    '-----------',
    'build - Build task',
    'perRequest21 - Listing for Java 21 opts',
    'OUTREQ21',
    '        ;;',
    '    esac',
    '    exit 0',
    '    ;;',
    'esac',
    'exit 0',
  }
  write_executable(vim.fs.joinpath(per_req_root, 'gradlew'), per_req_script)
  local per_req_cfg = config.resolve({
    profile = 'full',
    launcher = '/bin/sh',
    auto_install = false,
    progress = false,
    jdk = { scan_system = false, toolchains = false },
  })
  activation.save_trust({ projects = {} })
  activation.set_trust(per_req_root, true)
  gradle.setup(per_req_cfg)
  local per_req_first
  local per_req_second
  local per_req_s1 = gradle.discover_tasks(per_req_root, {
    cfg = per_req_cfg,
    jdk_opts = opts17,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    per_req_first = { ok = ok, err = err, tasks = tasks }
  end)
  local per_req_s2 = gradle.discover_tasks(per_req_root, {
    cfg = per_req_cfg,
    jdk_opts = opts21,
    ensure_jdk = false,
  }, function(ok, err, tasks)
    per_req_second = { ok = ok, err = err, tasks = tasks }
  end)
  check('per-request JDK discoveries both started', per_req_s1 and per_req_s2, true)
  check(
    'per-request JDK discoveries both complete',
    vim.wait(8000, function()
      return per_req_first ~= nil and per_req_second ~= nil
    end, 25),
    true
  )
  check('per-request JDK17 discovery ok', per_req_first and per_req_first.ok, true)
  check('per-request JDK21 discovery ok', per_req_second and per_req_second.ok, true)
  local per_req_first_names = task_set(per_req_first and per_req_first.tasks)
  local per_req_second_names = task_set(per_req_second and per_req_second.tasks)
  check('per-request JDK17 listing received', per_req_first_names.perRequest17, true)
  check('per-request JDK17 listing omits JDK21 task', per_req_first_names.perRequest21, nil)
  check('per-request JDK21 listing received', per_req_second_names.perRequest21, true)
  check('per-request JDK21 listing omits JDK17 task', per_req_second_names.perRequest17, nil)
  local per_req_marker_text = read_text(per_req_marker) or ''
  local _, per_req_spawns = per_req_marker_text:gsub('ARGS=tasks %-%-all', '')
  check('per-request JDKs dispatched separate processes', per_req_spawns, 2)
  check('per-request JDK17 runtime spawned', per_req_marker_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
  check('per-request JDK21 runtime spawned', per_req_marker_text:find('JAVA_HOME=' .. jdk21, 1, true) ~= nil, true)
  local per_req_project = gradle.resolve_project(per_req_root)
  local per_req_cache17 = task_set(gradle.tasks_for(per_req_project, {
    cfg = per_req_cfg,
    jdk_opts = opts17,
  }))
  local per_req_cache21 = task_set(gradle.tasks_for(per_req_project, {
    cfg = per_req_cfg,
    jdk_opts = opts21,
  }))
  check('per-request JDK17 cache lookup matches runtime', per_req_cache17.perRequest17, true)
  check('per-request JDK21 cache lookup matches runtime', per_req_cache21.perRequest21, true)

  -- Equivalent requests with the same jdk_opts still coalesce after trust.
  vim.fn.delete(per_req_marker)
  local per_req_equiv_count = 0
  local per_req_equiv_ok = {}
  local pe1 = gradle.discover_tasks(per_req_root, {
    cfg = per_req_cfg,
    jdk_opts = opts17,
    ensure_jdk = false,
  }, function(ok)
    per_req_equiv_count = per_req_equiv_count + 1
    per_req_equiv_ok[#per_req_equiv_ok + 1] = ok
  end)
  local pe2 = gradle.discover_tasks(per_req_root, {
    cfg = per_req_cfg,
    jdk_opts = opts17,
    ensure_jdk = false,
  }, function(ok)
    per_req_equiv_count = per_req_equiv_count + 1
    per_req_equiv_ok[#per_req_equiv_ok + 1] = ok
  end)
  check('equivalent per-request discovery started', pe1 and pe2, true)
  check(
    'equivalent per-request callbacks complete',
    vim.wait(8000, function()
      return per_req_equiv_count == 2
    end, 25),
    true
  )
  check('equivalent per-request callbacks succeed', vim.inspect(per_req_equiv_ok), vim.inspect({ true, true }))
  local _, equiv_spawns = (read_text(per_req_marker) or ''):gsub('ARGS=tasks %-%-all', '')
  check('equivalent per-request requests coalesce post-trust', equiv_spawns, 1)
  gradle.setup(cfg)

  -- Pending discovery cancellation settles callbacks once and never spawns
  -- Pending discovery cancellation settles callbacks once and never spawns
  -- after the held trust prompt is later approved.
  local saved_ui_select = vim.ui.select
  local saved_list_uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  local prompt_callbacks = {}
  vim.ui.select = function(_, _, callback)
    prompt_callbacks[#prompt_callbacks + 1] = callback
  end

  local pending_cancel_marker = vim.fs.joinpath(tmp, 'discover-pending-cancel.log')
  local pending_cancel_root = make_project('gradle-discover-pending-cancel', {
    marker = pending_cancel_marker,
    tasks_output = TASKS_OUTPUT,
  })
  activation.save_trust({ projects = {} })
  prompt_callbacks = {}
  local pending_cancel_states = {}
  local pending_cancel_started = gradle.discover_tasks(pending_cancel_root, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err)
    pending_cancel_states[#pending_cancel_states + 1] = { ok = ok, err = err }
  end)
  check('pending discovery trust prompt started', pending_cancel_started, true)
  check('pending discovery trust prompt shown', #prompt_callbacks, 1)
  check('pending discovery cancel returns true', gradle.cancel_discovery(pending_cancel_root), true)
  check('pending discovery cancel settles callback once', #pending_cancel_states, 1)
  check('pending discovery cancel callback canceled', pending_cancel_states[1] and pending_cancel_states[1].err, 'cancelled')
  prompt_callbacks[1](activation.TRUST_ACCEPT)
  vim.wait(200, function()
    return false
  end, 20)
  check('pending discovery cancel still settled once after approval', #pending_cancel_states, 1)
  check('pending discovery cancel never spawned wrapper', vim.fn.filereadable(pending_cancel_marker), 0)

  local pending_disable_marker = vim.fs.joinpath(tmp, 'discover-pending-disable.log')
  local pending_disable_root = make_project('gradle-discover-pending-disable', {
    marker = pending_disable_marker,
    tasks_output = TASKS_OUTPUT,
  })
  activation.save_trust({ projects = {} })
  prompt_callbacks = {}
  local pending_disable_states = {}
  local pending_disable_started = gradle.discover_tasks(pending_disable_root, {
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  }, function(ok, err)
    pending_disable_states[#pending_disable_states + 1] = { ok = ok, err = err }
  end)
  check('pending disable discovery started', pending_disable_started, true)
  check('pending disable trust prompt shown', #prompt_callbacks, 1)
  gradle.setup(config.resolve({ profile = 'core', launcher = '/bin/sh' }))
  prompt_callbacks[1](activation.TRUST_ACCEPT)
  local pending_disable_failed = vim.wait(1000, function()
    return #pending_disable_states == 1
  end, 10)
  check('pending disable callback settled', pending_disable_failed, true)
  check('pending disable callback failed', pending_disable_states[1] and pending_disable_states[1].ok, false)
  check(
    'pending disable callback reports configuration change/disabled',
    pending_disable_states[1] and type(pending_disable_states[1].err) == 'string'
      and (pending_disable_states[1].err:find('configuration changed', 1, true) ~= nil
        or pending_disable_states[1].err:find('disabled', 1, true) ~= nil),
    true
  )
  vim.wait(150, function()
    return false
  end, 20)
  check('pending disable callback still settled once', #pending_disable_states, 1)
  check('pending disable never spawned wrapper', vim.fn.filereadable(pending_disable_marker), 0)
  gradle.setup(cfg)
  vim.ui.select = saved_ui_select
  vim.api.nvim_list_uis = saved_list_uis

  activation.save_trust({ projects = {} })
end

-- Keymaps and setup behavior ------------------------------------------------

local function mapping(lhs)
  local existing = vim.fn.maparg(lhs, 'n', false, true)
  if type(existing) ~= 'table' or next(existing) == nil then
    return nil
  end
  return existing
end

local function global_desc(lhs)
  local raw = vim.api.nvim_replace_termcodes(lhs, true, true, true)
  for _, entry in ipairs(vim.api.nvim_get_keymap('n')) do
    if entry.lhs == raw then
      return entry.desc
    end
  end
  return nil
end

local function test_keymaps_and_config()
  vim.g.mapleader = ' '
  local root = make_project('gradle-keymap', { marker = vim.fs.joinpath(tmp, 'keymap-wrapper.log') })
  activation.set_trust(root, true)

  local user_picker_calls = 0
  vim.keymap.set('n', '<leader>Gg', function()
    user_picker_calls = user_picker_calls + 1
  end, { desc = 'user gradle picker' })
  vim.keymap.set('n', '<leader>Gb', function() end, { desc = 'user gradle build' })
  local user_picker = mapping('<leader>Gg')
  local user_build = mapping('<leader>Gb')

  local cfg = make_cfg()
  gradle.setup(cfg)
  check('setup registers Overseer provider once', #registered_providers, 1)
  gradle.setup(cfg)
  check('repeat setup does not duplicate provider', #registered_providers, 1)
  check('existing user Gradle picker preserved', mapping('<leader>Gg') and mapping('<leader>Gg').desc, 'user gradle picker')
  check('existing user picker callback preserved', mapping('<leader>Gg') and mapping('<leader>Gg').callback, user_picker.callback)
  check('existing user Gradle build preserved', mapping('<leader>Gb') and mapping('<leader>Gb').desc, 'user gradle build')
  check('existing user build callback preserved', mapping('<leader>Gb') and mapping('<leader>Gb').callback, user_build.callback)
  check('Gradle execute shortcut registered', mapping('<leader>Ge') and mapping('<leader>Ge').desc, 'NetBeans LSP: Execute Gradle command')
  check('Gradle test shortcut registered', mapping('<leader>Gt') and mapping('<leader>Gt').desc, 'NetBeans LSP: Gradle test')
  check('Gradle run shortcut registered', mapping('<leader>Gr') and mapping('<leader>Gr').desc, 'NetBeans LSP: Gradle run')
  check('Gradle clean shortcut registered', mapping('<leader>Gc') and mapping('<leader>Gc').desc, 'NetBeans LSP: Gradle clean')
  check('Gradle tasks shortcut registered', mapping('<leader>Gw') and mapping('<leader>Gw').desc, 'NetBeans LSP: View running tasks')
  check('Overseer setup not called by integration', overseer_stub.setup_calls, 0)

  -- Shortcut callbacks dispatch to integration actions (dynamically).
  local calls = {}
  local saved_picker = gradle.open_task_picker
  local saved_execute = gradle.execute_command
  local saved_tasks = gradle.show_tasks
  local saved_run = gradle.run_task
  gradle.open_task_picker = function()
    calls.picker = (calls.picker or 0) + 1
  end
  gradle.execute_command = function()
    calls.execute = (calls.execute or 0) + 1
  end
  gradle.show_tasks = function()
    calls.tasks = (calls.tasks or 0) + 1
  end
  gradle.run_task = function(task)
    calls.run = task
  end
  mapping('<leader>Gt').callback()
  check('test shortcut callback runs Gradle test', calls.run, 'test')
  mapping('<leader>Gr').callback()
  check('run shortcut callback runs Gradle run', calls.run, 'run')
  mapping('<leader>Gc').callback()
  check('clean shortcut callback runs Gradle clean', calls.run, 'clean')
  mapping('<leader>Ge').callback()
  check('execute shortcut callback prompts execute', calls.execute, 1)
  mapping('<leader>Gw').callback()
  check('tasks shortcut callback shows tasks', calls.tasks, 1)
  gradle.open_task_picker = saved_picker
  gradle.execute_command = saved_execute
  gradle.show_tasks = saved_tasks
  gradle.run_task = saved_run

  -- Reconfigure keymaps: custom clean key, disabled execute, old owned maps removed.
  local cfg_reconfigured = make_cfg({
    gradle = {
      keymaps = {
        picker = '<leader>Gg',
        execute = false,
        build = '<leader>Gb',
        test = '<leader>Gt',
        run = '<leader>Gr',
        clean = '<leader>Gx',
        tasks = '<leader>Gw',
      },
    },
  })
  gradle.setup(cfg_reconfigured)
  check('reconfigured clean shortcut registered', mapping('<leader>Gx') and mapping('<leader>Gx').desc, 'NetBeans LSP: Gradle clean')
  check('old clean shortcut removed', mapping('<leader>Gc'), nil)
  check('disabled execute shortcut removed', mapping('<leader>Ge'), nil)
  check('user picker survives reconfiguration', mapping('<leader>Gg').desc, 'user gradle picker')
  check('user build survives reconfiguration', mapping('<leader>Gb').desc, 'user gradle build')

  -- Core profile / shortcuts disabled removes only plugin-owned maps.
  local core_cfg = config.resolve({ profile = 'core', launcher = '/bin/sh' })
  gradle.setup(core_cfg)
  check('core removes owned test shortcut', mapping('<leader>Gt'), nil)
  check('core removes owned clean shortcut', mapping('<leader>Gx'), nil)
  check('core keeps user picker mapping', mapping('<leader>Gg').desc, 'user gradle picker')
  check('core keeps user build mapping', mapping('<leader>Gb').desc, 'user gradle build')

  -- Buffer-local shadow survives cleanup of an owned global mapping.
  gradle.setup(cfg)
  local shadow_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(shadow_buf)
  vim.keymap.set('n', '<leader>Gt', function() end, { desc = 'buffer gradle test', buffer = shadow_buf })
  check('plugin global shortcut installed before shadow cleanup', global_desc('<leader>Gt'), 'NetBeans LSP: Gradle test')
  check('buffer-local shortcut shadows global map', mapping('<leader>Gt').desc, 'buffer gradle test')
  gradle.setup(core_cfg)
  check('shadowed global plugin shortcut removed on core', global_desc('<leader>Gt'), nil)
  check('buffer-local shadow shortcut preserved on core', mapping('<leader>Gt').desc, 'buffer gradle test')
  vim.api.nvim_buf_delete(shadow_buf, { force = true })
  check('buffer-local map gone with buffer', mapping('<leader>Gt'), nil)

  -- Special-key shortcuts compare canonical lhs values.
  vim.keymap.set('n', '<leader><C-x>', function() end, { desc = 'user control gradle' })
  local user_control = mapping('<leader><C-x>')
  local control_cfg = make_cfg({
    gradle = {
      keymaps = {
        picker = '<leader>Gg',
        execute = '<leader>Ge',
        build = '<leader>Gb',
        test = '<leader>Gt',
        run = '<leader>Gr',
        clean = '<leader><C-x>',
        tasks = '<leader>Gw',
      },
    },
  })
  gradle.setup(control_cfg)
  check('special-key user map preserved', mapping('<leader><C-x>') and mapping('<leader><C-x>').desc, 'user control gradle')
  check('special-key user callback preserved', mapping('<leader><C-x>') and mapping('<leader><C-x>').callback, user_control.callback)
  gradle.setup(core_cfg)
  check('special-key user map survives core cleanup', mapping('<leader><C-x>') and mapping('<leader><C-x>').desc, 'user control gradle')
  vim.keymap.del('n', '<leader><C-x>')
  gradle.setup(control_cfg)
  check('plugin can own special-key shortcut', mapping('<leader><C-x>') and mapping('<leader><C-x>').desc, 'NetBeans LSP: Gradle clean')
  gradle.setup(core_cfg)
  check('plugin-owned special-key shortcut removed on core', mapping('<leader><C-x>'), nil)

  -- Interactive execute prompt passes parsed task arguments without a shell.
  gradle.setup(cfg)
  local saved_input = vim.ui.input
  local input_prompt
  local input_opts
  vim.ui.input = function(opts, callback)
    input_prompt = opts.prompt
    input_opts = opts
    callback('build --info "two words"')
  end
  local execute_calls = {}
  gradle.run_task = function(args, opts)
    execute_calls[#execute_calls + 1] = { args = args, opts = opts }
    return true
  end
  gradle.execute_command({ project = root })
  check('execute prompt text', type(input_prompt), 'string')
  check('execute prompt called once', #execute_calls, 1)
  check('execute prompt parsed args', vim.inspect(execute_calls[1] and execute_calls[1].args), vim.inspect({
    'build',
    '--info',
    'two words',
  }))
  vim.ui.input = function(_, callback)
    callback('./gradlew clean --info')
  end
  gradle.execute_command({ project = root })
  check('execute prompt strips leading wrapper executable', #execute_calls, 2)
  check(
    'execute prompt wrapper command parsed',
    vim.inspect(execute_calls[2] and execute_calls[2].args),
    vim.inspect({ 'clean', '--info' })
  )
  vim.ui.input = function(opts, callback)
    input_opts = opts
    callback('build "unterminated')
  end
  notifications = {}
  gradle.execute_command({ project = root })
  check('unterminated quote notified', last_notification_contains('unterminated quote'), true)
  check('unterminated quote not executed', #execute_calls, 2)
  vim.ui.input = function(_, callback)
    callback('')
  end
  gradle.execute_command({ project = root })
  check('empty execute input ignored', #execute_calls, 2)
  vim.ui.input = saved_input

  -- Task picker discovers on demand, gates trust, and runs chosen task.
  local picker_root = make_project('gradle-picker', {
    marker = vim.fs.joinpath(tmp, 'picker-wrapper.log'),
    tasks_output = TASKS_OUTPUT,
  })
  activation.save_trust({ projects = {} })
  local picker_prepared = gradle.prepare_invocation({ 'tasks', '--all' }, {
    project = picker_root,
    cfg = cfg,
  })
  check('picker prepare resolves', type(picker_prepared), 'table')
  notifications = {}
  local picker_untrusted = gradle.open_task_picker({ project = picker_root, cfg = cfg, jdk_opts = jdk_opts, ensure_jdk = false })
  check('picker refuses untrusted project', picker_untrusted, false)
  check(
    'picker untrusted warns trust',
    last_notification_contains('not trusted') or last_notification_contains('project is not trusted'),
    true
  )
  activation.set_trust(picker_root, true)
  local picker_calls = {}
  local saved_select = vim.ui.select
  local selected_tasks
  vim.ui.select = function(items, select_opts, callback)
    selected_tasks = items
    picker_calls.prompt = select_opts and select_opts.prompt
    -- select the discovered custom task
    local choice
    for _, item in ipairs(items) do
      if item.name == 'customTask' then
        choice = item
        break
      end
    end
    callback(choice)
  end
  local picker_run_calls = {}
  gradle.run_task = function(args, run_opts)
    picker_run_calls[#picker_run_calls + 1] = { args = args, opts = run_opts }
    return true
  end
  local picker_started = gradle.open_task_picker({
    project = picker_root,
    cfg = cfg,
    jdk_opts = jdk_opts,
    ensure_jdk = false,
  })
  check('picker discovery started', picker_started, true)
  check(
    'picker select invoked',
    vim.wait(8000, function()
      return selected_tasks ~= nil
    end, 25),
    true
  )
  check('picker prompt text', picker_calls.prompt, 'Gradle task')
  local has_custom = false
  for _, item in ipairs(selected_tasks or {}) do
    if item.name == 'customTask' then
      has_custom = true
    end
  end
  check('picker includes discovered custom task', has_custom, true)
  check(
    'picker selected task runs once',
    vim.wait(1000, function()
      return #picker_run_calls == 1
    end, 10),
    true
  )
  check('picker runs selected custom task', picker_run_calls[1] and picker_run_calls[1].args, 'customTask')
  vim.ui.select = saved_select
  gradle.run_task = saved_run
  activation.save_trust({ projects = {} })

  -- Configuration validation rejects malformed Gradle options.
  local bad_keymap, bad_keymap_err = config.resolve({
    gradle = { keymaps = { build = 42 } },
  })
  check('invalid gradle keymap value rejected', bad_keymap, nil)
  check(
    'invalid gradle keymap error names option',
    type(bad_keymap_err) == 'string' and bad_keymap_err:find('gradle.keymaps.build', 1, true) ~= nil,
    true
  )
  local bad_enabled, bad_enabled_err = config.resolve({
    gradle = { enabled = 'yes' },
  })
  check('invalid gradle.enabled rejected', bad_enabled, nil)
  check(
    'invalid gradle.enabled error names option',
    type(bad_enabled_err) == 'string' and bad_enabled_err:find('gradle.enabled', 1, true) ~= nil,
    true
  )
  local disabled_keymap = config.resolve({
    profile = 'full',
    gradle = { keymaps = { build = false } },
  })
  check('gradle keymap false accepted', disabled_keymap and disabled_keymap.gradle.keymaps.build, false)
end

local function run_test(name, fn)
  local ok, err = pcall(fn)
  if not ok then
    failures = failures + 1
    io.stdout:write(('ERROR in %s: %s\n'):format(name, tostring(err)))
  end
end

run_test('project detection', test_project_detection)
run_test('executable resolution', test_executable_resolution)
run_test('shared JDK resolution', test_shared_jdk_resolution)
run_test('invocation and trust roots', test_invocation_and_trust_roots)
run_test('module wrapper context', test_module_wrapper_context)
run_test('trust gating', test_trust_gating)
run_test('task discovery', test_task_discovery)
run_test('keymaps and config', test_keymaps_and_config)

vim.env.HOME = saved_env.HOME
vim.env.JAVA_HOME = saved_env.JAVA_HOME
vim.env.PATH = saved_env.PATH
vim.env.GRADLE_HOME = saved_env.GRADLE_HOME
vim.env.GRADLE_USER_HOME = saved_env.GRADLE_USER_HOME
vim.env.GRADLE_OPTS = saved_env.GRADLE_OPTS
vim.env.JAVA_OPTS = saved_env.JAVA_OPTS
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME
vim.notify = original_notify
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('GRADLE PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d Gradle checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
