--- Phase 2.6 checks: Maven integration (project/nested/multi-module roots,
--- mvnw preference, existing/managed Maven fallback, Maven JDK resolution,
--- per-invocation wrapper/JAVA_HOME isolation, maven.nvim console hook,
--- keymaps without clobbering user config, and managed Maven installation).
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/maven.lua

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

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local saved_env = {
  HOME = vim.env.HOME,
  JAVA_HOME = vim.env.JAVA_HOME,
  PATH = vim.env.PATH,
  MAVEN_HOME = vim.env.MAVEN_HOME,
  M2_HOME = vim.env.M2_HOME,
  MAVEN_ARGS = vim.env.MAVEN_ARGS,
  MAVEN_BASEDIR = vim.env.MAVEN_BASEDIR,
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
}
vim.env.HOME = vim.fs.joinpath(tmp, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.JAVA_HOME = nil
vim.env.MAVEN_HOME = nil
vim.env.M2_HOME = nil
vim.env.MAVEN_ARGS = nil
vim.env.MAVEN_BASEDIR = nil
vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data')
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')
vim.env.XDG_CONFIG_HOME = vim.fs.joinpath(tmp, 'config')

require('netbeans_lsp.progress').setup({ progress = false })
local notifications = {}
local original_notify = vim.notify
vim.notify = function(msg, level)
  notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end

local activation = require('netbeans_lsp.activation')
local config = require('netbeans_lsp.config')
local jdk = require('netbeans_lsp.jdk')
local state = require('netbeans_lsp.state')
local download = require('netbeans_lsp.download')
local maven = require('netbeans_lsp.integrations.maven')

local function last_notification_contains(text)
  for i = #notifications, 1, -1 do
    if notifications[i].msg:find(text, 1, true) then
      return true
    end
  end
  return false
end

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

local function write_executable(path, lines)
  write_file(path, lines)
  vim.fn.setfperm(path, 'rwxr-xr-x')
end

local function make_maven_project()
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-multi-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project>',
    '  <modelVersion>4.0.0</modelVersion>',
    '  <modules>',
    '    <module>app</module>',
    '    <module>lib</module>',
    '  </modules>',
    '  <properties><maven.compiler.release>17</maven.compiler.release></properties>',
    '</project>',
  })
  write_file(vim.fs.joinpath(root, 'app', 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion></project>',
  })
  write_file(vim.fs.joinpath(root, 'lib', 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion></project>',
  })
  write_file(vim.fs.joinpath(root, 'app', 'src', 'Main.java'), { 'class Main {}' })
  -- Independent nested build not listed as a module.
  local standalone = touch_dir(vim.fs.joinpath(root, 'examples', 'standalone'))
  write_file(vim.fs.joinpath(standalone, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion></project>',
  })
  write_file(vim.fs.joinpath(standalone, 'src', 'Standalone.java'), { 'class Standalone {}' })
  return root, standalone
end

local function test_project_detection_and_nested_projects()
  local root, standalone = make_maven_project()
  local marker = vim.fs.joinpath(tmp, 'mvnw-marker.txt')
  write_executable(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nPWD=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$PWD\" \"$*\" > '" .. marker .. "'",
  })
  write_executable(vim.fs.joinpath(standalone, 'mvnw'), { '#!/bin/sh', 'exit 0' })

  local project = maven.resolve_project(vim.fs.joinpath(root, 'app', 'src', 'Main.java'))
  check('module file resolves aggregator root', project and project.root, root)
  check('module file resolves aggregator pom', project and project.pom_xml, vim.fs.joinpath(root, 'pom.xml'))
  check('module file resolves aggregator mvnw', project and project.wrapper, vim.fs.joinpath(root, 'mvnw'))
  check('module wrapper root recorded', project and project.wrapper_root, root)

  local nested = maven.resolve_project(vim.fs.joinpath(standalone, 'src', 'Standalone.java'))
  check('unlisted nested Maven build keeps own root', nested and nested.root, standalone)
  check('nested preferred own wrapper', nested and nested.wrapper, vim.fs.joinpath(standalone, 'mvnw'))
  local module_wrapper = vim.fs.joinpath(root, 'app', 'mvnw')
  write_executable(module_wrapper, { '#!/bin/sh', 'exit 0' })
  local module_project = maven.resolve_project(vim.fs.joinpath(root, 'app', 'src', 'Main.java'))
  check('module file still resolves aggregator root', module_project and module_project.root, root)
  check('module-local wrapper preferred from module starting dir', module_project and module_project.wrapper, module_wrapper)

  local modules = maven.modules(root)
  table.sort(modules)
  check('multi-module POM lists modules', vim.inspect(modules), vim.inspect({
    vim.fs.joinpath(root, 'app'),
    vim.fs.joinpath(root, 'lib'),
  }))

  local workspace = touch_dir(vim.fs.joinpath(tmp, 'maven-workspace'))
  local nested_a = touch_dir(vim.fs.joinpath(workspace, 'services', 'a'))
  write_file(vim.fs.joinpath(nested_a, 'pom.xml'), { '<project></project>' })
  local nested_b = touch_dir(vim.fs.joinpath(workspace, 'tools', 'b'))
  write_file(vim.fs.joinpath(nested_b, 'pom.xml'), { '<project><modelVersion>4.0.0</modelVersion></project>' })
  touch_dir(vim.fs.joinpath(workspace, 'target', 'ignored'))
  write_file(vim.fs.joinpath(workspace, 'target', 'ignored', 'pom.xml'), { '<project></project>' })
  local discovered = maven.discover_projects(workspace, { depth = 3 })
  check('nested Maven projects discovered', #discovered, 2)
  check('nested Maven discovery first sorted', discovered[1] and discovered[1].root, nested_a)
  check('nested Maven discovery second sorted', discovered[2] and discovered[2].root, nested_b)
  check('ignored target Maven project skipped', vim.tbl_contains(vim.tbl_map(function(p)
    return p.root
  end, discovered), vim.fs.joinpath(workspace, 'target', 'ignored')), false)
  local nested_under_root = maven.discover_projects(root, { depth = 4 })
  local nested_roots = vim.tbl_map(function(p)
    return p.root
  end, nested_under_root)
  check('discover under project root includes root', vim.tbl_contains(nested_roots, root), true)
  check('discover under project root includes unlisted nested build', vim.tbl_contains(nested_roots, standalone), true)
  check('discover under project root dedupes aggregator modules', #nested_roots, 2)
end

local function test_executable_resolution()
  local root, standalone = make_maven_project()
  local wrapper = vim.fs.joinpath(root, 'mvnw')
  write_executable(wrapper, { '#!/bin/sh', 'exit 0' })
  write_executable(vim.fs.joinpath(standalone, 'mvnw'), { '#!/bin/sh', 'exit 0' })

  local explicit = vim.fs.joinpath(tmp, 'explicit-mvn')
  write_executable(explicit, { '#!/bin/sh', 'exit 0' })
  local resolved = maven.resolve_executable(root, {
    cfg = { maven = { executable = explicit } },
  })
  check('explicit maven.executable wins over wrapper', resolved and resolved.executable, explicit)
  check('explicit executable source', resolved and resolved.source, 'maven.executable')
  local missing, missing_err = maven.resolve_executable(root, {
    cfg = { maven = { executable = vim.fs.joinpath(tmp, 'missing-mvn') } },
  })
  check('invalid explicit executable rejected', missing, nil)
  check('invalid explicit error mentions executable', type(missing_err) == 'string' and missing_err:find('executable', 1, true) ~= nil, true)

  local wrapper_res = maven.resolve_executable(root, { cfg = {} })
  check('project mvnw preferred over PATH/managed', wrapper_res and wrapper_res.executable, wrapper)
  check('mvnw source', wrapper_res and wrapper_res.source, 'mvnw')

  local no_wrapper = touch_dir(vim.fs.joinpath(tmp, 'maven-no-wrapper'))
  write_file(vim.fs.joinpath(no_wrapper, 'pom.xml'), { '<project></project>' })
  local maven_home = touch_dir(vim.fs.joinpath(tmp, 'maven-home'))
  local home_exe = vim.fs.joinpath(maven_home, 'bin', 'mvn')
  write_executable(home_exe, { '#!/bin/sh', 'exit 0' })
  vim.env.MAVEN_HOME = maven_home
  local home_res = maven.resolve_executable(no_wrapper, { cfg = {} })
  check('MAVEN_HOME fallback', home_res and home_res.executable, home_exe)
  check('MAVEN_HOME source', home_res and home_res.source, 'MAVEN_HOME')
  vim.env.MAVEN_HOME = nil

  local path_bin = touch_dir(vim.fs.joinpath(tmp, 'path-bin'))
  local path_exe = vim.fs.joinpath(path_bin, 'mvn')
  write_executable(path_exe, { '#!/bin/sh', 'exit 0' })
  local saved_path = vim.env.PATH
  vim.env.PATH = path_bin
  local path_res = maven.resolve_executable(no_wrapper, { cfg = {} })
  check('existing mvn on PATH fallback', path_res and path_res.executable, path_exe)
  check('PATH mvn source', path_res and path_res.source, 'PATH (mvn)')

  -- Managed Maven fallback when no wrapper/PATH/env exists.
  vim.env.PATH = touch_dir(vim.fs.joinpath(tmp, 'empty-path'))
  local managed_dir = touch_dir(vim.fs.joinpath(state.data_paths().maven, '3.9.11'))
  local managed_exe = vim.fs.joinpath(managed_dir, 'bin', 'mvn')
  write_executable(managed_exe, { '#!/bin/sh', 'exit 0' })
  local managed_res = maven.resolve_executable(no_wrapper, { cfg = {} })
  check('managed Maven fallback', managed_res and managed_res.executable, managed_exe)
  check('managed Maven source', managed_res and managed_res.source, 'managed (3.9.11)')
  local managed_found = maven.find_managed()
  check('find_managed reports managed version', managed_found and managed_found.version, '3.9.11')

  -- Newer managed version sorts first.
  local newer_dir = touch_dir(vim.fs.joinpath(state.data_paths().maven, '3.9.12'))
  local newer_exe = vim.fs.joinpath(newer_dir, 'bin', 'mvn')
  write_executable(newer_exe, { '#!/bin/sh', 'exit 0' })
  local newest = maven.find_managed()
  check('managed Maven picks highest version', newest and newest.executable, newer_exe)
  local missing_exact = maven.find_managed({ version = '9.9.9' })
  check('managed Maven exact requested version does not substitute another version', missing_exact, nil)

  vim.env.PATH = vim.fs.joinpath(tmp, 'empty-path')
  vim.fn.delete(state.data_paths().maven, 'rf')
  local none_res, none_err = maven.resolve_executable(no_wrapper, { cfg = {} })
  check('missing Maven returns nil', none_res, nil)
  check(
    'missing Maven error actionable',
    type(none_err) == 'string' and none_err:find('Maven executable not found', 1, true) ~= nil,
    true
  )
  vim.env.PATH = saved_path
end

local function test_maven_jdk_resolution()
  local jdk17 = make_fake_jdk('maven-jdk17', 17, '17.0.16')
  local jdk21 = make_fake_jdk('maven-jdk21', 21, '21.0.9')
  local opts = {
    dirs = { jdk17, jdk21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  }
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-jdk-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><properties><maven.compiler.release>17</maven.compiler.release></properties></project>',
  })
  local r17 = jdk.resolve_maven({ jdk = { scan_system = false, toolchains = false } }, root, opts)
  check('Maven target 17 selects exact JDK 17', r17 and r17.home, jdk17)
  check('Maven resolver major', r17 and r17.major, 17)
  check('Maven resolver effective', r17 and r17.effective, 'maven_jdk')

  local only17 = {
    dirs = { jdk17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  }
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><properties><maven.compiler.release>11</maven.compiler.release></properties></project>',
  })
  local fallback = jdk.resolve_maven({ jdk = { scan_system = false, toolchains = false } }, root, only17)
  check('Maven target 11 falls back to newer JDK 17', fallback and fallback.home, jdk17)
  check('Maven fallback note recorded', fallback and fallback.notes and fallback.notes[#fallback.notes]:find('compatible JDK 17', 1, true) ~= nil, true)

  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><properties><maven.compiler.release>21</maven.compiler.release></properties></project>',
  })
  local too_old = jdk.resolve_maven({ jdk = { scan_system = false, toolchains = false } }, root, only17)
  check('Maven target 21 rejects older JDK 17', too_old and too_old.error ~= nil, true)
  check('Maven incompatible error mentions JDK', too_old and type(too_old.error) == 'string' and too_old.error:find('no compatible JDK', 1, true) ~= nil, true)

  -- Maven toolchains are separate from the JVM launching Maven. An older
  -- toolchain target must not pull JAVA_HOME down to that old JDK.
  local jdk8 = make_fake_jdk('maven-jdk8', 8, '1.8.0_504')
  local toolchain_root = touch_dir(vim.fs.joinpath(tmp, 'maven-toolchain-project'))
  write_file(vim.fs.joinpath(toolchain_root, 'pom.xml'), {
    '<project>',
    '  <properties><maven.compiler.release>8</maven.compiler.release></properties>',
    '  <build><plugins><plugin>',
    '    <artifactId>maven-toolchains-plugin</artifactId>',
    '    <configuration><toolchains><jdk><version>8</version><vendor>temurin</vendor></jdk></toolchains></configuration>',
    '  </plugin></plugins></build>',
    '</project>',
  })
  local toolchain_req = jdk.project_requirements(toolchain_root)
  check('Maven toolchain parsed separately', toolchain_req.maven_toolchain and toolchain_req.maven_toolchain.version, '8')
  check('Maven toolchain vendor parsed', toolchain_req.maven_toolchain and toolchain_req.maven_toolchain.vendor, 'temurin')
  check('Maven toolchain does not become compile target metadata', toolchain_req.toolchain_major, nil)
  check('Maven compiler release still parsed', toolchain_req.maven_compile_major, 8)
  local older_toolchain_runtime = jdk.resolve_maven({
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  }, toolchain_root, {
    dirs = { jdk8, jdk21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('older Maven toolchain still launches Maven on newer server runtime', older_toolchain_runtime and older_toolchain_runtime.home, jdk21)
  check('older Maven toolchain runtime major', older_toolchain_runtime and older_toolchain_runtime.major, 21)
  check(
    'older Maven toolchain requirement retained separately',
    older_toolchain_runtime and older_toolchain_runtime.toolchain and older_toolchain_runtime.toolchain.requirement.version,
    '8'
  )

  local toolchains_path = vim.fs.joinpath(tmp, 'home', '.m2', 'toolchains.xml')
  write_file(toolchains_path, {
    '<toolchains>',
    '  <toolchain><type>jdk</type><provides><version>1.8.0_504</version><vendor>Temurin</vendor></provides>',
    '    <configuration><jdkHome>' .. jdk8 .. '</jdkHome></configuration></toolchain>',
    '  <toolchain><type>jdk</type><provides><version>17.0.20</version><vendor>Temurin</vendor></provides>',
    '    <configuration><jdkHome>' .. jdk17 .. '</jdkHome></configuration></toolchain>',
    '  <toolchain><type>jdk</type><provides><version>21</version><vendor>adoptium</vendor></provides>',
    '    <configuration><jdkHome>' .. jdk21 .. '</jdkHome></configuration></toolchain>',
    '</toolchains>',
  })
  check('Maven toolchain exact version does not match full provided version', jdk.match_maven_toolchain({
    version = '17',
    vendor = 'temurin',
  }, {
    version = '17.0.20',
    vendor = 'Temurin',
    home = jdk17,
  }), false)
  check('Maven toolchain range matches full provided version', jdk.match_maven_toolchain({
    version = '[17,18)',
    vendor = 'teMuRiN',
  }, {
    version = '17.0.20',
    vendor = 'Temurin',
    home = jdk17,
  }), true)
  check('Maven Java 8 range matches 1.8 version', jdk.match_maven_toolchain({
    version = '[1.8,1.9)',
  }, {
    version = '1.8.0_504',
    vendor = 'Temurin',
    home = jdk8,
  }), true)
  check('Maven toolchain vendor mismatch rejected', jdk.match_maven_toolchain({
    version = '[17,25)',
    vendor = 'temurin',
  }, {
    version = '21',
    vendor = 'adoptium',
    home = jdk21,
  }), false)
  local union_range = jdk.parse_maven_version_range('(,1.8],[17,25)')
  check('Maven toolchain union range parsed', union_range and #union_range.intervals, 2)

  local range_root = touch_dir(vim.fs.joinpath(tmp, 'maven-toolchain-range'))
  write_file(vim.fs.joinpath(range_root, 'pom.xml'), {
    '<project>',
    '  <properties>',
    '    <jdk.min>17</jdk.min>',
    '    <jdk.max>25</jdk.max>',
    '    <jdk.vendor>temurin</jdk.vendor>',
    '  </properties>',
    '  <build><plugins><plugin>',
    '    <artifactId>maven-toolchains-plugin</artifactId>',
    '    <configuration><toolchains><jdk>',
    '      <version>[${jdk.min},${jdk.max})</version>',
    '      <vendor>${jdk.vendor}</vendor>',
    '    </jdk></toolchains></configuration>',
    '  </plugin></plugins></build>',
    '</project>',
  })
  local range_requirement = jdk.parse_maven_toolchain(range_root)
  check('Maven toolchain range property resolution', range_requirement and range_requirement.version, '[17,25)')
  check('Maven toolchain vendor property resolution', range_requirement and range_requirement.vendor, 'temurin')
  local range_toolchain = jdk.resolve_maven_toolchain({}, range_root, { toolchains_file = toolchains_path })
  check('Maven toolchain range/vendor selects matching toolchain', range_toolchain and range_toolchain.matched, true)
  check('Maven toolchain selected home', range_toolchain and range_toolchain.home, jdk17)
  check('Maven toolchain selected provided version', range_toolchain and range_toolchain.version, '17.0.20')
  local range_runtime = jdk.resolve_maven({
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  }, range_root, {
    dirs = { jdk17, jdk21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('Maven runtime and toolchain are resolved independently', range_runtime and range_runtime.home, jdk21)
  check('Maven runtime toolchain resolution matched', range_runtime and range_runtime.toolchain and range_runtime.toolchain.matched, true)
  check('Maven runtime differs from selected toolchain JDK', range_runtime and range_runtime.toolchain and range_runtime.toolchain.home, jdk17)

  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><properties><maven.compiler.release>17</maven.compiler.release></properties></project>',
  })
  local explicit = jdk.resolve_maven({ maven_jdk = jdk21, jdk = { scan_system = false, toolchains = false } }, root, opts)
  check('explicit maven_jdk overrides target', explicit and explicit.home, jdk21)
  check('explicit maven_jdk source', explicit and explicit.source, 'maven_jdk')
  local via_function = jdk.resolve_maven({
    maven_jdk = function(path)
      check('maven_jdk function receives root', path, root)
      return jdk17
    end,
    jdk = { scan_system = false, toolchains = false },
  }, root, opts)
  check('maven_jdk function resolves path', via_function and via_function.home, jdk17)
  local via_nested = jdk.resolve_maven({
    maven = { jdk_home = jdk21 },
    jdk = { scan_system = false, toolchains = false },
  }, root, opts)
  check('maven.jdk_home explicit override resolves', via_nested and via_nested.home, jdk21)
  local explicit_bad = jdk.resolve_maven({ maven_jdk = vim.fs.joinpath(tmp, 'missing-jdk') }, root, opts)
  check('invalid explicit maven_jdk errors', explicit_bad and explicit_bad.error ~= nil, true)
  local nil_function = jdk.resolve_maven({
    maven_jdk = function()
      return nil
    end,
    jdk = { scan_system = false, toolchains = false },
  }, root, opts)
  check('maven_jdk function returning nil falls back to project target', nil_function and nil_function.home, jdk17)
  local error_function = jdk.resolve_maven({
    maven_jdk = function()
      error('resolver boom')
    end,
    jdk = { scan_system = false, toolchains = false },
  }, root, opts)
  check(
    'maven_jdk function errors are reported',
    error_function and type(error_function.error) == 'string' and error_function.error:find('resolver boom', 1, true) ~= nil,
    true
  )
  local conflicting_toolchain = touch_dir(vim.fs.joinpath(tmp, 'maven-toolchain-conflict'))
  write_file(vim.fs.joinpath(conflicting_toolchain, '.java-version'), { '21' })
  write_file(vim.fs.joinpath(conflicting_toolchain, 'pom.xml'), {
    '<project><build><plugins><plugin>',
    '<artifactId>maven-toolchains-plugin</artifactId>',
    '<configuration><toolchains><jdkToolchain><version>17</version></jdkToolchain></toolchains></configuration>',
    '</plugin></plugins></build></project>',
  })
  local conflict_runtime = jdk.resolve_maven({
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  }, conflicting_toolchain, {
    dirs = { jdk17, jdk21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('java-version runtime stays independent from Maven toolchain', conflict_runtime and conflict_runtime.major, 21)
  check(
    'Maven plugin-level jdkToolchain still parsed as toolchain requirement',
    conflict_runtime and conflict_runtime.toolchain and conflict_runtime.toolchain.requirement.version,
    '17'
  )
  local conflict_req = jdk.project_requirements(conflicting_toolchain)
  check('java-version target remains 21', conflict_req.target_major, 21)
  check('plugin jdkToolchain does not override target', conflict_req.maven_compile_major, nil)

  local plain = touch_dir(vim.fs.joinpath(tmp, 'maven-no-target'))
  write_file(vim.fs.joinpath(plain, 'pom.xml'), { '<project></project>' })
  local server_fallback = jdk.resolve_maven({
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  }, plain, {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('no Maven target prefers resolved server JDK', server_fallback and server_fallback.home, jdk21)
  check('server fallback effective server', server_fallback and server_fallback.effective, 'server')

  -- Explicit Maven JDK ensure path installs a missing target JDK when allowed.
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><properties><maven.compiler.release>17</maven.compiler.release></properties></project>',
  })
  local installer = require('netbeans_lsp.installer')
  local original_ensure_jdk = installer.ensure_jdk
  local ensured_cfg
  local ensured
  installer.ensure_jdk = function(use_cfg, request)
    ensured_cfg = use_cfg
    ensured = request
    return {
      home = jdk17,
      info = { home = jdk17, major = 17, version = '17.0.16', vendor = 'Temurin' },
      source = 'managed (17)',
      installed = true,
    }, nil
  end
  local ensured_project, ensured_err = jdk.resolve_maven({
    auto_install = true,
    jdk = { scan_system = false, toolchains = false, auto_install = true },
  }, root, {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
    ensure = true,
  })
  installer.ensure_jdk = original_ensure_jdk
  check('project Maven target ensures missing JDK', type(ensured_project), 'table')
  check('project Maven target ensure no error', ensured_err, nil)
  check('Maven JDK ensure receives cfg', type(ensured_cfg), 'table')
  check('project Maven target ensure requested Java 17', ensured and ensured.major, 17)
  check('project Maven target ensure uses managed JDK', ensured_project and ensured_project.home, jdk17)
  check('project Maven target ensure marks installed', ensured_project and ensured_project.installed, true)
  local disabled_ensure_calls = 0
  installer.ensure_jdk = function()
    disabled_ensure_calls = disabled_ensure_calls + 1
    return nil, 'must not install'
  end
  local disabled_ensure = jdk.resolve_maven({
    auto_install = false,
    jdk = { scan_system = false, toolchains = false, auto_install = true },
  }, root, {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
    ensure = true,
  })
  installer.ensure_jdk = original_ensure_jdk
  check('disabled Maven auto-install does not ensure JDK', disabled_ensure_calls, 0)
  check('disabled Maven auto-install reports missing JDK', disabled_ensure and disabled_ensure.error ~= nil, true)
end

local function test_invocation_launcher_and_custom_executable()
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-launch-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><properties><maven.compiler.release>17</maven.compiler.release></properties></project>',
  })
  local marker = vim.fs.joinpath(tmp, 'maven-launch-marker.txt')
  local custom_marker = vim.fs.joinpath(tmp, 'maven-custom-marker.txt')
  write_executable(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nPWD=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$PWD\" \"$*\" > '" .. marker .. "'",
  })
  write_executable(vim.fs.joinpath(root, 'custom-mvn'), {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nPWD=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$PWD\" \"$*\" > '" .. custom_marker .. "'",
  })
  local jdk17 = make_fake_jdk('maven-launch-jdk17', 17, '17.0.16')
  local jdk21 = make_fake_jdk('maven-launch-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'core',
    jdk = { scan_system = false, toolchains = false },
  })
  vim.env.JAVA_HOME = jdk21
  activation.set_trust(root, true)
  local invocation, err = maven.resolve_invocation('mvn', {
    '--file="' .. vim.fs.joinpath(root, 'pom.xml') .. '"',
    'test',
  }, nil, cfg, {
    ensure_managed = false,
    jdk_opts = {
      dirs = { jdk17, jdk21 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    },
  })
  check('resolve_invocation succeeds', type(invocation), 'table')
  check('resolve_invocation no error', err, nil)
  check('resolve_invocation prefers project wrapper', invocation and invocation.executable, vim.fs.joinpath(root, 'mvnw'))
  check('resolve_invocation chooses project JDK', invocation and invocation.java_home, jdk17)
  check('resolve_invocation cwd project root', invocation and invocation.cwd, root)
  check('resolve_invocation project root recorded', invocation and invocation.root, root)
  check('resolve_invocation pom path recorded', invocation and invocation.pom_xml, vim.fs.joinpath(root, 'pom.xml'))
  check('launcher script exists', invocation and vim.fn.filereadable(invocation.launcher), 1)
  check('launcher script executable', invocation and vim.fn.executable(invocation.launcher), 1)
  local launcher_text = invocation and read_text(invocation.launcher) or ''
  check('launcher exports project JAVA_HOME', launcher_text:find("JAVA_HOME='" .. jdk17 .. "'", 1, true) ~= nil, true)
  check('launcher execs resolved executable', launcher_text:find(vim.fs.joinpath(root, 'mvnw'), 1, true) ~= nil, true)
  check('global JAVA_HOME unchanged after resolution', vim.env.JAVA_HOME, jdk21)

  local run = vim.system({
    invocation.launcher,
    '--file=' .. vim.fs.joinpath(root, 'pom.xml'),
    'test',
  }, { cwd = invocation.cwd, text = true }):wait()
  check('launcher executes wrapper successfully', run.code, 0)
  local marker_text = read_text(marker) or ''
  check('wrapper child sees project JAVA_HOME', marker_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
  check('wrapper child sees project cwd', marker_text:find('PWD=' .. root, 1, true) ~= nil, true)
  check('wrapper child receives maven args', marker_text:find('--file=' .. vim.fs.joinpath(root, 'pom.xml') .. ' test', 1, true) ~= nil, true)
  check('parent JAVA_HOME still unchanged after command', vim.env.JAVA_HOME, jdk21)

  -- Preserve maven.nvim's custom executable and resolve relative paths from cwd.
  local custom, custom_err = maven.resolve_invocation('./custom-mvn', {
    '--file=' .. vim.fs.joinpath(root, 'pom.xml'),
    'verify',
  }, root, cfg, {
    ensure_managed = false,
    jdk_opts = {
      dirs = { jdk17, jdk21 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    },
  })
  check('custom maven.nvim executable resolves', custom and custom.executable, vim.fs.joinpath(root, 'custom-mvn'))
  check('custom executable no error', custom_err, nil)
  check('custom executable source preserved', custom and custom.source, 'maven.nvim mvn_executable')
  local custom_run = vim.system({ custom.launcher, 'verify' }, { cwd = root, text = true }):wait()
  check('custom launcher executes', custom_run.code, 0)
  local custom_text = read_text(custom_marker) or ''
  check('custom executable receives project JAVA_HOME', custom_text:find('JAVA_HOME=' .. jdk17, 1, true) ~= nil, true)
  check('custom executable receives verify arg', custom_text:find('ARGS=verify', 1, true) ~= nil, true)

  -- A module-local wrapper is used even when running the aggregator POM.
  local aggregate = touch_dir(vim.fs.joinpath(tmp, 'maven-aggregate-wrapper'))
  write_file(vim.fs.joinpath(aggregate, 'pom.xml'), {
    '<project><modules><module>app</module></modules>',
    '<properties><maven.compiler.release>17</maven.compiler.release></properties></project>',
  })
  write_file(vim.fs.joinpath(aggregate, 'app', 'pom.xml'), { '<project></project>' })
  local module_wrapper = vim.fs.joinpath(aggregate, 'app', 'mvnw')
  write_executable(module_wrapper, { '#!/bin/sh', 'exit 0' })
  local aggregate_invocation, aggregate_err = maven.resolve_invocation('mvn', {
    '--file=' .. vim.fs.joinpath(aggregate, 'app', 'pom.xml'),
    'validate',
  }, nil, cfg, {
    ensure_managed = false,
    jdk_opts = {
      dirs = { jdk17 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    },
  })
  check('module-local wrapper invocation resolves', type(aggregate_invocation), 'table')
  check('module-local wrapper invocation no error', aggregate_err, nil)
  check('module-local wrapper selected for aggregator invocation', aggregate_invocation and aggregate_invocation.executable, module_wrapper)
  check('module invocation cwd is aggregator root', aggregate_invocation and aggregate_invocation.cwd, aggregate)
  check('module invocation root is aggregator', aggregate_invocation and aggregate_invocation.root, aggregate)

  -- MavenExec without --file resolves cwd from the current project buffer, not
  -- from an unrelated editor working directory.
  local other_cwd = touch_dir(vim.fs.joinpath(tmp, 'maven-other-cwd'))
  local saved_cwd = vim.uv.cwd()
  vim.uv.chdir(other_cwd)
  local project_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(project_buf, vim.fs.joinpath(root, 'src', 'Main.java'))
  write_file(vim.fs.joinpath(root, 'src', 'Main.java'), { 'class Main {}' })
  vim.api.nvim_set_current_buf(project_buf)
  local buffer_invocation, buffer_err = maven.resolve_invocation('mvn', { 'validate' }, nil, cfg, {
    ensure_managed = false,
    jdk_opts = {
      dirs = { jdk17, jdk21 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    },
  })
  vim.uv.chdir(saved_cwd)
  check('no-file invocation resolves', type(buffer_invocation), 'table')
  check('no-file invocation no error', buffer_err, nil)
  check('no-file invocation uses project root cwd', buffer_invocation and buffer_invocation.cwd, root)
  vim.api.nvim_buf_delete(project_buf, { force = true })
  vim.env.JAVA_HOME = nil
end

local function test_console_hook_and_keymaps()
  vim.g.mapleader = ' '
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-hook-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), { '<project></project>' })
  local java_file = vim.fs.joinpath(root, 'src', 'Main.java')
  write_file(java_file, { 'class Main {}' })
  write_executable(vim.fs.joinpath(root, 'mvnw'), { '#!/bin/sh', 'exit 0' })
  local jdk21 = make_fake_jdk('maven-hook-jdk21', 21, '21.0.9')

  -- Stub maven.nvim modules and record console invocations.
  local console_calls = {}
  local maven_config = {
    options = {
      mvn_executable = 'mvn',
      default_arguments_view = {
        arguments = {
          { arg = '-DskipTests', value = 'true', enabled = true },
          { arg = '-Ddisabled', value = 'true', enabled = false },
        },
      },
    },
  }
  package.loaded['maven.config'] = maven_config
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      console_calls[#console_calls + 1] = {
        command = command,
        args = args,
        show_output = show_output,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  local opened_projects = 0
  local opened_execute = 0
  local maven_setup_calls = 0
  package.loaded['maven'] = {
    setup = function(options)
      maven_setup_calls = maven_setup_calls + 1
      check('maven.nvim lazy initialization passes options table', type(options), 'table')
    end,
    toggle_projects_view = function()
      opened_projects = opened_projects + 1
    end,
    show_execution_view = function()
      opened_execute = opened_execute + 1
    end,
  }

  local function mapping(lhs)
    local existing = vim.fn.maparg(lhs, 'n', false, true)
    if type(existing) ~= 'table' or next(existing) == nil then
      return nil
    end
    return existing
  end
  -- Existing user shortcuts must never be replaced.
  local user_mm_calls = 0
  vim.keymap.set('n', '<leader>mm', function()
    user_mm_calls = user_mm_calls + 1
  end, { desc = 'user maven projects' })
  vim.keymap.set('n', '<leader>mt', function() end, { desc = 'user maven test' })
  local user_mm = mapping('<leader>mm')
  local user_mt = mapping('<leader>mt')

  local existing_console = require('maven.utils.console').execute_command
  local cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  check('hook project trust saved', activation.set_trust(root, true), true)
  maven.setup(cfg)
  check('existing user maven projects map preserved', mapping('<leader>mm').desc, 'user maven projects')
  check('existing user maven projects callback preserved', mapping('<leader>mm').callback, user_mm.callback)
  check('existing user maven test map preserved', mapping('<leader>mt').desc, 'user maven test')
  check('existing user maven test callback preserved', mapping('<leader>mt').callback, user_mt.callback)
  check('execute shortcut registered', mapping('<leader>me') and mapping('<leader>me').desc, 'NetBeans LSP: Execute Maven command')
  check('clean shortcut registered', mapping('<leader>mc') and mapping('<leader>mc').desc, 'NetBeans LSP: Maven clean')
  check('package shortcut registered', mapping('<leader>mp') and mapping('<leader>mp').desc, 'NetBeans LSP: Maven package')
  check('install shortcut registered', mapping('<leader>mi') and mapping('<leader>mi').desc, 'NetBeans LSP: Maven install')
  check('verify shortcut registered', mapping('<leader>mv') and mapping('<leader>mv').desc, 'NetBeans LSP: Maven verify')

  local set_cfg = vim.deepcopy(cfg)
  set_cfg.maven.executable = nil
  maven.resolve_invocation = (function(original)
    return function(command, args, cwd, use_cfg, opts)
      opts = vim.tbl_extend('force', opts or {}, {
        jdk_opts = {
          dirs = { jdk21 },
          scan_system = false,
          toolchains = false,
          include_env = false,
        },
      })
      return original(command, args, cwd, use_cfg or set_cfg, opts)
    end
  end)(maven.resolve_invocation)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, java_file)
  vim.api.nvim_set_current_buf(buf)
  local ok_run = maven.run_goal('test', { path = java_file })
  check('run_goal with maven.nvim console succeeds', ok_run, true)
  check('console hook called original once', #console_calls, 1)
  local call = console_calls[1]
  check('console hook passes generated launcher', call and call.command, call and call.command and call.command:match('maven/run/') ~= nil and call.command or '')
  check('console hook args include goal', call and vim.tbl_contains(call.args, 'test'), true)
  check('console hook args include file pom', call and vim.tbl_contains(call.args, '--file=' .. vim.fs.joinpath(root, 'pom.xml')), true)
  check('console hook args include enabled default argument', call and vim.tbl_contains(call.args, '-DskipTests=true'), true)
  check('console hook args omit disabled default argument', call and vim.tbl_contains(call.args, '-Ddisabled=true'), false)
  check('console hook sets project cwd', call and call.cwd, root)
  check('maven.nvim options untouched by integration', maven_config.options.mvn_executable, 'mvn')

  -- Keymap callbacks preserve maven.nvim UI actions and run goals.
  local me = mapping('<leader>me')
  local mp = mapping('<leader>mp')
  check('execute shortcut callback is callable', type(me and me.callback), 'function')
  check('package shortcut callback is callable', type(mp and mp.callback), 'function')
  me.callback()
  check('execute shortcut opens maven execute view', opened_execute, 1)
  check('plain maven.nvim initialized once before UI use', maven_setup_calls, 1)
  me.callback()
  check('reopening maven.nvim execute view keeps single initialization', maven_setup_calls, 1)
  local calls_before = #console_calls
  mp.callback()
  check('package shortcut runs maven package goal', #console_calls, calls_before + 1)
  check('package shortcut goal passed to console', console_calls[#console_calls].args and vim.tbl_contains(console_calls[#console_calls].args, 'package'), true)

  -- Reconfigure keymaps: custom clean key, disabled execute; old owned maps removed.
  local cfg_reconfigured = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    maven = {
      keymaps = {
        projects = '<leader>mm',
        execute = false,
        clean = '<leader>x',
      },
    },
  })
  maven.setup(cfg_reconfigured)
  check('reconfigured clean shortcut registered', mapping('<leader>x') and mapping('<leader>x').desc, 'NetBeans LSP: Maven clean')
  check('old clean shortcut removed', mapping('<leader>mc'), nil)
  check('disabled execute shortcut removed', mapping('<leader>me'), nil)
  check('user projects map survives reconfiguration', mapping('<leader>mm').desc, 'user maven projects')
  check('user test map survives reconfiguration', mapping('<leader>mt').desc, 'user maven test')

  -- Core profile / shortcuts disabled removes only plugin-owned maps.
  local core_cfg = config.resolve({ profile = 'core', launcher = '/bin/sh' })
  maven.setup(core_cfg)
  check('core profile removes owned maven shortcut', mapping('<leader>x'), nil)
  check('core profile keeps user mapping', mapping('<leader>mm').desc, 'user maven projects')
  check('core profile keeps other user mapping', mapping('<leader>mt').desc, 'user maven test')

  -- A buffer-local user map can shadow a plugin-owned global map without hiding
  -- it from cleanup, and must survive full -> core reconfiguration.
  maven.setup(cfg)
  local shadow_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(shadow_buf)
  vim.keymap.set('n', '<leader>mc', function() end, { desc = 'buffer maven clean', buffer = shadow_buf })
  local function global_desc(lhs)
    local raw = vim.api.nvim_replace_termcodes(lhs, true, true, true)
    for _, entry in ipairs(vim.api.nvim_get_keymap('n')) do
      if entry.lhs == raw then
        return entry.desc
      end
    end
    return nil
  end
  check('plugin global shortcut installed before shadow cleanup', global_desc('<leader>mc'), 'NetBeans LSP: Maven clean')
  check('buffer-local shortcut shadows global map', mapping('<leader>mc').desc, 'buffer maven clean')
  maven.setup(core_cfg)
  check('shadowed global plugin shortcut removed on core', global_desc('<leader>mc'), nil)
  check('buffer-local shadow shortcut preserved on core', mapping('<leader>mc').desc, 'buffer maven clean')
  vim.api.nvim_set_current_buf(buf)
  check('buffer-local mapping still present on its buffer', (function()
    for _, entry in ipairs(vim.api.nvim_buf_get_keymap(shadow_buf, 'n')) do
      if entry.lhs == vim.api.nvim_replace_termcodes('<leader>mc', true, true, true) then
        return entry.desc
      end
    end
    return nil
  end)(), 'buffer maven clean')
  vim.api.nvim_buf_delete(shadow_buf, { force = true })

  -- Special-key shortcuts compare canonical lhs values: a user global mapping
  -- on the same control-key lhs must not be overwritten by a configured shortcut.
  vim.keymap.set('n', '<leader><C-x>', function() end, { desc = 'user control clean' })
  local user_control = mapping('<leader><C-x>')
  local control_cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    maven = { keymaps = { clean = '<leader><C-x>' } },
    jdk = { scan_system = false, toolchains = false },
  })
  maven.setup(control_cfg)
  check('special-key user map preserved', mapping('<leader><C-x>') and mapping('<leader><C-x>').desc, 'user control clean')
  check('special-key user callback preserved', mapping('<leader><C-x>') and mapping('<leader><C-x>').callback, user_control.callback)
  maven.setup(core_cfg)
  check('special-key user map survives core cleanup', mapping('<leader><C-x>') and mapping('<leader><C-x>').desc, 'user control clean')
  vim.keymap.del('n', '<leader><C-x>')
  maven.setup(control_cfg)
  check('plugin can own special-key shortcut', mapping('<leader><C-x>') and mapping('<leader><C-x>').desc, 'NetBeans LSP: Maven clean')
  maven.setup(core_cfg)
  check('plugin-owned special-key shortcut removed on core', mapping('<leader><C-x>'), nil)
  maven.setup(cfg)

  -- Custom user executable remains intact when maven.nvim is configured with one.
  local custom = vim.fs.joinpath(root, 'custom-mvn')
  write_executable(custom, { '#!/bin/sh', 'exit 0' })
  maven_config.options.mvn_executable = custom
  maven.setup(cfg)
  console_calls = {}
  local saved_resolve = maven.resolve_invocation
  maven.resolve_invocation = (function(original)
    return function(command, args, cwd, use_cfg, opts)
      opts = vim.tbl_extend('force', opts or {}, {
        jdk_opts = {
          dirs = { jdk21 },
          scan_system = false,
          toolchains = false,
          include_env = false,
        },
      })
      return original(command, args, cwd, use_cfg or set_cfg, opts)
    end
  end)(saved_resolve)
  maven.run_goal('validate', { path = java_file })
  check('custom maven.nvim option preserved', maven_config.options.mvn_executable, custom)
  check('custom maven.nvim option used by hook', #console_calls, 1)
  local launcher_text = read_text(console_calls[1] and console_calls[1].command) or ''
  check('custom option resolved into launcher', launcher_text:find(custom, 1, true) ~= nil, true)
  maven.resolve_invocation = saved_resolve
  check('console module still wrapped', require('maven.utils.console').execute_command ~= existing_console, true)
  vim.api.nvim_buf_delete(buf, { force = true })
end

local function test_trust_gates()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-trust-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), { '<project></project>' })
  local java_file = vim.fs.joinpath(root, 'src', 'Main.java')
  write_file(java_file, { 'class Main {}' })
  local marker = vim.fs.joinpath(tmp, 'maven-trust-marker.txt')
  write_executable(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
    "printf 'PWD=%s\\nARGS=%s\\n' \"$PWD\" \"$*\" > '" .. marker .. "'",
  })
  local jdk21 = make_fake_jdk('maven-trust-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local calls = {}
  local stub_console = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        show_output = show_output,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  package.loaded['maven.utils.console'] = stub_console
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)
  local function wait_failed(state_ref)
    return vim.wait(1000, function()
      return state_ref.value == 'FAILED'
    end, 10)
  end

  -- Unknown project in a headless session must be refused by the existing
  -- trust policy, for both run_goal and direct maven.nvim console calls.
  activation.save_trust({ projects = {} })
  calls = {}
  local unknown_state = { value = 'PENDING' }
  local unknown_ok = maven.run_goal('validate', {
    path = java_file,
    callback = function(result)
      unknown_state.value = result
    end,
  })
  check('unknown headless console run_goal refused', unknown_ok, false)
  check('unknown headless console run_goal not queued', #calls, 0)
  check('unknown headless console run_goal callback failed', wait_failed(unknown_state), true)

  local console = require('maven.utils.console')
  local direct_console_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file="' .. vim.fs.joinpath(root, 'pom.xml') .. '"', 'validate' }, true, function(result)
    direct_console_state.value = result
  end)
  check('unknown headless maven.nvim console not queued', #calls, 0)
  check('unknown headless maven.nvim console callback failed', wait_failed(direct_console_state), true)

  -- Explicitly denied project is refused even though the trust store has a decision.
  check('explicit trust denial saved', activation.set_trust(root, false), true)
  calls = {}
  local denied_state = { value = 'PENDING' }
  local denied_ok = maven.run_goal('validate', {
    path = java_file,
    callback = function(result)
      denied_state.value = result
    end,
  })
  check('denied console run_goal refused', denied_ok, false)
  check('denied console run_goal not queued', #calls, 0)
  check('denied console run_goal callback failed', wait_failed(denied_state), true)
  local denied_direct_console_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file="' .. vim.fs.joinpath(root, 'pom.xml') .. '"', 'validate' }, true, function(result)
    denied_direct_console_state.value = result
  end)
  check('denied maven.nvim console not queued', #calls, 0)
  check('denied maven.nvim console callback failed', wait_failed(denied_direct_console_state), true)

  -- Direct runner fallback is refused for denied projects too.
  package.loaded['maven.utils.console'] = nil
  maven.setup(cfg)
  vim.fn.delete(marker)
  local denied_direct_state = { value = 'PENDING' }
  local denied_direct_ok = maven.run_goal('validate', {
    path = java_file,
    silent = true,
    callback = function(result)
      denied_direct_state.value = result
    end,
  })
  check('denied direct goal refused', denied_direct_ok, false)
  check('denied direct goal never launched wrapper', vim.fn.filereadable(marker), 0)
  check('denied direct goal callback failed', wait_failed(denied_direct_state), true)

  -- Trusted project works through both the console and direct fallback paths.
  package.loaded['maven.utils.console'] = stub_console
  maven.setup(cfg)
  check('project trust saved', activation.set_trust(root, true), true)
  calls = {}
  local trusted_ok = maven.run_goal('validate', { path = java_file })
  check('trusted console run_goal queued', trusted_ok, true)
  check('trusted console run_goal queued exactly once', #calls, 1)
  check(
    'trusted console run_goal uses project wrapper',
    calls[1] and read_text(calls[1].command):find(vim.fs.joinpath(root, 'mvnw'), 1, true) ~= nil,
    true
  )
  package.loaded['maven.utils.console'] = nil
  maven.setup(cfg)
  vim.fn.delete(marker)
  local trusted_direct_state = { value = 'PENDING' }
  local trusted_direct_ok = maven.run_goal('validate', {
    path = java_file,
    silent = true,
    callback = function(result)
      trusted_direct_state.value = result
    end,
  })
  check('trusted direct goal starts', trusted_direct_ok, true)
  check(
    'trusted direct goal succeeds',
    vim.wait(10000, function()
      return trusted_direct_state.value ~= 'PENDING'
    end, 25),
    true
  )
  check('trusted direct goal callback succeeds', trusted_direct_state.value, 'SUCCEED')
  local trusted_marker = read_text(marker) or ''
  check('trusted direct goal executed wrapper', trusted_marker:find('validate', 1, true) ~= nil, true)

  -- An inherited wrapper checkout must also be trusted, separately from the
  -- Maven build root itself.
  package.loaded['maven.utils.console'] = stub_console
  maven.setup(cfg)
  local workspace = touch_dir(vim.fs.joinpath(tmp, 'maven-trust-workspace'))
  local service = touch_dir(vim.fs.joinpath(workspace, 'service'))
  write_file(vim.fs.joinpath(service, 'pom.xml'), { '<project></project>' })
  local service_java = vim.fs.joinpath(service, 'src', 'Main.java')
  write_file(service_java, { 'class Main {}' })
  local workspace_wrapper = vim.fs.joinpath(workspace, 'mvnw')
  write_executable(workspace_wrapper, { '#!/bin/sh', 'exit 0' })
  activation.save_trust({ projects = {} })
  activation.set_trust(service, true)
  calls = {}
  local wrapper_unknown_ok = maven.run_goal('validate', { path = service_java })
  check('run_goal refused when inherited wrapper checkout is untrusted', wrapper_unknown_ok, false)
  check('untrusted inherited wrapper not queued', #calls, 0)
  activation.set_trust(workspace, false)
  calls = {}
  local wrapper_denied_ok = maven.run_goal('validate', { path = service_java })
  check('run_goal refused when inherited wrapper checkout is denied', wrapper_denied_ok, false)
  check('denied inherited wrapper not queued', #calls, 0)
  activation.set_trust(workspace, true)
  calls = {}
  local wrapper_trusted_ok = maven.run_goal('validate', { path = service_java })
  check('run_goal allowed when build root and wrapper checkout are trusted', wrapper_trusted_ok, true)
  check('trusted inherited wrapper queued once', #calls, 1)
  check(
    'trusted inherited wrapper selected',
    calls[1] and read_text(calls[1].command):find(workspace_wrapper, 1, true) ~= nil,
    true
  )

  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_trust_revalidation()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local saved_ui_select = vim.ui.select
  local saved_list_uis = vim.api.nvim_list_uis
  local saved_set_trust = activation.set_trust
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-reval-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), { '<project></project>' })
  local java_file = vim.fs.joinpath(root, 'src', 'Main.java')
  write_file(java_file, { 'class Main {}' })
  write_executable(vim.fs.joinpath(root, 'mvnw'), { '#!/bin/sh', 'exit 0' })
  local jdk21 = make_fake_jdk('maven-reval-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local calls = {}
  local stub_console = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  package.loaded['maven.utils.console'] = stub_console
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  local prompts = {}
  vim.ui.select = function(_, _, callback)
    prompts[#prompts + 1] = callback
  end
  local function wait_state(state_ref)
    return vim.wait(1000, function()
      return state_ref.value ~= 'PENDING'
    end, 10)
  end

  -- Accept, then revoke trust before the scheduled continuation runs.
  activation.save_trust({ projects = {} })
  prompts = {}
  calls = {}
  local revoke_state = { value = 'PENDING' }
  local pending_ok = maven.run_goal('validate', {
    path = java_file,
    callback = function(result)
      revoke_state.value = result
    end,
  })
  check('accept-then-revoke prompt pending', pending_ok, true)
  check('accept-then-revoke prompt held', #prompts, 1)
  prompts[1](activation.TRUST_ACCEPT)
  activation.set_trust(root, false)
  check('accept-then-revoke callback fails', wait_state(revoke_state), true)
  check('accept-then-revoke callback state FAILED', revoke_state.value, 'FAILED')
  check('accept-then-revoke did not queue command', #calls, 0)
  check('accept-then-revoke decision is revoked', activation.get_decision(root, cfg), false)

  -- Multi-root prompts revalidate both roots before dispatching; revoking the
  -- first root after the second prompt was accepted must still refuse dispatch.
  local workspace = touch_dir(vim.fs.joinpath(tmp, 'maven-reval-workspace'))
  local service = touch_dir(vim.fs.joinpath(workspace, 'service'))
  write_file(vim.fs.joinpath(service, 'pom.xml'), { '<project></project>' })
  local service_java = vim.fs.joinpath(service, 'src', 'Main.java')
  write_file(service_java, { 'class Main {}' })
  write_executable(vim.fs.joinpath(workspace, 'mvnw'), { '#!/bin/sh', 'exit 0' })
  activation.save_trust({ projects = {} })
  prompts = {}
  calls = {}
  local multi_state = { value = 'PENDING' }
  local multi_ok = maven.run_goal('validate', {
    path = service_java,
    callback = function(result)
      multi_state.value = result
    end,
  })
  check('multi-root prompt pending', multi_ok, true)
  check('multi-root first prompt held', #prompts, 1)
  prompts[1](activation.TRUST_ACCEPT)
  local second_prompt_ready = vim.wait(1000, function()
    return #prompts >= 2
  end, 10)
  check('multi-root second prompt held', second_prompt_ready, true)
  check('multi-root prompts both roots', #prompts, 2)
  prompts[2](activation.TRUST_ACCEPT)
  activation.set_trust(service, false)
  check('multi-root revoked callback fails', wait_state(multi_state), true)
  check('multi-root revoked callback state FAILED', multi_state.value, 'FAILED')
  check('multi-root revocation did not queue command', #calls, 0)

  -- A failed trust-store write must not authorize dispatch even if the UI
  -- callback reported acceptance.
  activation.save_trust({ projects = {} })
  prompts = {}
  calls = {}
  local write_fail_state = { value = 'PENDING' }
  activation.set_trust = function()
    return nil, 'ENOSPC: trust write failed'
  end
  local write_fail_ok = maven.run_goal('validate', {
    path = java_file,
    callback = function(result)
      write_fail_state.value = result
    end,
  })
  check('trust-store failure prompt pending', write_fail_ok, true)
  check('trust-store failure prompt held', #prompts, 1)
  prompts[1](activation.TRUST_ACCEPT)
  activation.set_trust = saved_set_trust
  check('trust-store failure callback fails', wait_state(write_fail_state), true)
  check('trust-store failure callback state FAILED', write_fail_state.value, 'FAILED')
  check('trust-store failure did not queue command', #calls, 0)
  check('trust-store failure leaves no decision', activation.get_decision(root, cfg), nil)

  -- Commands accepted while trust was valid but waiting behind an active
  -- console command must be revalidated immediately before upstream dispatch.
  activation.set_trust(root, true)
  local queued_calls = {}
  local active_finish
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      queued_calls[#queued_calls + 1] = {
        command = command,
        args = args,
        cwd = cwd,
      }
      callback('STARTED')
      active_finish = callback
    end,
  }
  maven.setup(cfg)
  local queue_console = require('maven.utils.console')
  local pom_arg = '--file=' .. vim.fs.joinpath(root, 'pom.xml')
  local first_states = {}
  queue_console.execute_command('mvn', { pom_arg, 'validate' }, true, function(state)
    first_states[#first_states + 1] = state
  end)
  check('queued console test first command starts', #queued_calls, 1)
  check('queued console test first callback STARTED', first_states[1], 'STARTED')
  local second_states = {}
  queue_console.execute_command('mvn', { pom_arg, 'package' }, true, function(state)
    second_states[#second_states + 1] = state
  end)
  check('queued console test second command parked upstream', #queued_calls, 1)
  check('queued console test second callback PENDING', second_states[1], 'PENDING')
  activation.set_trust(root, false)
  active_finish('SUCCEED')
  check(
    'queued console test revoked command fails',
    vim.wait(1000, function()
      return second_states[#second_states] == 'FAILED'
    end, 10),
    true
  )
  check('queued console test revoked command never spawned', #queued_calls, 1)
  check('queued console test first command completed', first_states[#first_states], 'SUCCEED')

  -- Unloading the maven console cancels parked commands and fails their pending
  -- callbacks once without spawning them.
  activation.set_trust(root, true)
  local unload_calls = {}
  local unload_active_finish
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      unload_calls[#unload_calls + 1] = {
        command = command,
        args = args,
        cwd = cwd,
      }
      callback('STARTED')
      unload_active_finish = callback
    end,
  }
  maven.setup(cfg)
  local unload_console = require('maven.utils.console')
  local existing_console_buf = vim.fn.bufnr('maven://MavenConsole')
  if existing_console_buf >= 0 and vim.api.nvim_buf_is_valid(existing_console_buf) then
    vim.api.nvim_buf_delete(existing_console_buf, { force = true })
  end
  local console_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(console_buf, 'maven://MavenConsole')
  local unload_first = {}
  local unload_second = {}
  unload_console.execute_command('mvn', { pom_arg, 'slow' }, true, function(state)
    unload_first[#unload_first + 1] = state
  end)
  unload_console.execute_command('mvn', { pom_arg, 'second' }, true, function(state)
    unload_second[#unload_second + 1] = state
  end)
  check('console unload fixture first active', #unload_calls, 1)
  check('console unload fixture second parked', unload_second[1], 'PENDING')
  check('console unload fixture second not queued before unload', #unload_calls, 1)
  vim.api.nvim_buf_delete(console_buf, { force = true })
  check('console unload cancels parked command', vim.inspect(unload_second), vim.inspect({ 'PENDING', 'FAILED' }))
  check('console unload never spawns parked command', #unload_calls, 1)
  unload_active_finish('FAILED')
  vim.wait(50, function()
    return false
  end, 10)
  local first_failed = 0
  for _, state in ipairs(unload_first) do
    if state == 'FAILED' then
      first_failed = first_failed + 1
    end
  end
  check('console unload active callback failed once', first_failed, 1)
  check('console unload parked callback failed once', #unload_second, 2)

  -- Parked commands re-resolve their effective invocation before dispatch, so
  -- inherited selector changes (MAVEN_ARGS) are revalidated against trust.
  local changed_denied = touch_dir(vim.fs.joinpath(tmp, 'maven-reval-changed'))
  write_file(vim.fs.joinpath(changed_denied, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion></project>',
  })
  activation.save_trust({ projects = {} })
  activation.set_trust(root, true)
  activation.set_trust(changed_denied, false)
  local selector_calls = {}
  local selector_finish
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      selector_calls[#selector_calls + 1] = {
        command = command,
        args = args,
        cwd = cwd,
      }
      callback('STARTED')
      selector_finish = callback
    end,
  }
  maven.setup(cfg)
  local selector_console = require('maven.utils.console')
  local selector_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(selector_buf, java_file)
  vim.api.nvim_set_current_buf(selector_buf)
  vim.env.MAVEN_ARGS = nil
  local selector_first = {}
  local selector_second = {}
  selector_console.execute_command('mvn', { 'validate' }, true, function(state)
    selector_first[#selector_first + 1] = state
  end)
  check('parked selector fixture first starts', #selector_calls, 1)
  selector_console.execute_command('mvn', { 'validate' }, true, function(state)
    selector_second[#selector_second + 1] = state
  end)
  check('parked selector fixture second parked', #selector_calls, 1)
  check('parked selector fixture second pending', selector_second[1], 'PENDING')
  vim.env.MAVEN_ARGS = '-f ' .. vim.fs.joinpath(changed_denied, 'pom.xml')
  selector_finish('SUCCEED')
  check(
    'parked selector change fails callback',
    vim.wait(1000, function()
      return selector_second[#selector_second] == 'FAILED'
    end, 10),
    true
  )
  check('parked selector change never dispatches denied target', #selector_calls, 1)
  check('parked selector change fails pending callback once', #selector_second, 2)
  check('parked selector fixture first completes', selector_first[#selector_first], 'SUCCEED')
  vim.env.MAVEN_ARGS = nil
  vim.api.nvim_buf_delete(selector_buf, { force = true })

  vim.ui.select = saved_ui_select
  vim.api.nvim_list_uis = saved_list_uis
  activation.set_trust = saved_set_trust
  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_alternate_pom_trust()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local parent = touch_dir(vim.fs.joinpath(tmp, 'maven-alt-parent'))
  local alt_dir = touch_dir(vim.fs.joinpath(parent, 'alt'))
  write_file(vim.fs.joinpath(alt_dir, 'custom-pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion></project>',
  })
  write_file(vim.fs.joinpath(alt_dir, 'pom.xml.placeholder'), { '' })
  local fake_mvn = vim.fs.joinpath(tmp, 'alternate-mvn')
  write_executable(fake_mvn, { '#!/bin/sh', 'exit 0' })
  local jdk21 = make_fake_jdk('maven-alt-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    maven = { executable = fake_mvn },
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local calls = {}
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)
  local console = require('maven.utils.console')
  local plain_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(plain_buf)
  local saved_cwd = vim.uv.cwd()

  -- Absolute alternate POM in an explicitly denied directory with no pom.xml.
  activation.save_trust({ projects = {} })
  activation.set_trust(alt_dir, false)
  calls = {}
  local denied_state = { value = 'PENDING' }
  console.execute_command('mvn', { '-f', vim.fs.joinpath(alt_dir, 'custom-pom.xml'), 'validate' }, true, function(state)
    denied_state.value = state
  end)
  check('denied alternate POM console not queued', #calls, 0)
  check(
    'denied alternate POM console callback fails',
    vim.wait(1000, function()
      return denied_state.value == 'FAILED'
    end, 10),
    true
  )

  -- Relative alternate POM resolves against the cwd handed to Maven.
  vim.uv.chdir(parent)
  calls = {}
  local relative_denied_state = { value = 'PENDING' }
  console.execute_command('mvn', { '-f', 'alt/custom-pom.xml', 'validate' }, true, function(state)
    relative_denied_state.value = state
  end)
  check('denied relative alternate POM not queued', #calls, 0)
  check(
    'denied relative alternate POM callback fails',
    vim.wait(1000, function()
      return relative_denied_state.value == 'FAILED'
    end, 10),
    true
  )
  local relative_invocation = maven.resolve_invocation('mvn', { '-f', 'alt/custom-pom.xml', 'validate' }, nil, cfg, {
    ensure_managed = false,
  })
  check('relative alternate POM launch cwd preserved', relative_invocation and relative_invocation.cwd, parent)
  check(
    'relative alternate POM target resolved against launch cwd',
    relative_invocation and relative_invocation.pom_target,
    vim.fs.joinpath(alt_dir, 'custom-pom.xml')
  )
  check('relative alternate POM owner derived', relative_invocation and relative_invocation.pom_owner, alt_dir)

  -- Trusted alternate POM (relative path) queues with matching launch cwd.
  activation.set_trust(parent, true)
  activation.set_trust(alt_dir, false)
  calls = {}
  console.execute_command('mvn', { '-f', 'alt/custom-pom.xml', 'validate' }, true)
  check('alternate POM owner denied under trusted parent', #calls, 0)
  activation.set_trust(alt_dir, true)
  calls = {}
  console.execute_command('mvn', { '--file=alt/custom-pom.xml', 'validate' }, true)
  check('trusted relative alternate POM queued', #calls, 1)
  check('trusted relative alternate POM cwd agrees with target base', calls[1] and calls[1].cwd, parent)

  -- Trusted absolute alternate POM queues.
  vim.uv.chdir(saved_cwd)
  calls = {}
  console.execute_command('mvn', { '--file=' .. vim.fs.joinpath(alt_dir, 'custom-pom.xml'), 'validate' }, true)
  check('trusted absolute alternate POM queued', #calls, 1)
  check('trusted absolute alternate POM cwd is target owner', calls[1] and calls[1].cwd, alt_dir)

  -- Editor-selected module wrapper context is preserved separately from the
  -- alternate POM owner used for trust.
  local context_root = touch_dir(vim.fs.joinpath(tmp, 'maven-alt-context'))
  local context_app = touch_dir(vim.fs.joinpath(context_root, 'app'))
  write_file(vim.fs.joinpath(context_root, 'pom.xml'), {
    '<project><modules><module>app</module></modules></project>',
  })
  write_file(vim.fs.joinpath(context_app, 'pom.xml'), { '<project></project>' })
  local context_java = vim.fs.joinpath(context_app, 'src', 'Main.java')
  write_file(context_java, { 'class Main {}' })
  write_executable(vim.fs.joinpath(context_root, 'mvnw'), { '#!/bin/sh', 'exit 0' })
  local context_child_wrapper = vim.fs.joinpath(context_app, 'mvnw')
  write_executable(context_child_wrapper, { '#!/bin/sh', 'exit 0' })
  activation.set_trust(context_root, true)
  activation.set_trust(context_app, true)
  activation.set_trust(alt_dir, true)
  local context_cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  maven.setup(context_cfg)
  local context_project = maven.resolve_project(context_java)
  calls = {}
  console.execute_command(
    'mvn',
    { '--file=' .. vim.fs.joinpath(alt_dir, 'custom-pom.xml'), 'validate' },
    true,
    nil,
    nil,
    { project = context_project }
  )
  check('alternate POM with editor context queued', #calls, 1)
  local context_launcher = calls[1] and read_text(calls[1].command) or ''
  check('alternate POM preserves editor-selected module wrapper', context_launcher:find(context_child_wrapper, 1, true) ~= nil, true)
  check('alternate POM context launch cwd remains reactor root', calls[1] and calls[1].cwd, context_root)

  vim.uv.chdir(saved_cwd)
  vim.api.nvim_buf_delete(plain_buf, { force = true })
  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_maven_argument_sources()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local args_root = touch_dir(vim.fs.joinpath(tmp, 'maven-args-root'))
  local trusted_dir = touch_dir(vim.fs.joinpath(args_root, 'trusted'))
  local denied_dir = touch_dir(vim.fs.joinpath(args_root, 'denied'))
  local trusted_pom = vim.fs.joinpath(trusted_dir, 'pom.xml')
  local denied_pom = vim.fs.joinpath(denied_dir, 'pom.xml')
  write_file(trusted_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  write_file(denied_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  local fake_mvn = vim.fs.joinpath(tmp, 'arguments-mvn')
  write_executable(fake_mvn, { '#!/bin/sh', 'exit 0' })
  local jdk21 = make_fake_jdk('maven-args-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    maven = { executable = fake_mvn },
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local calls = {}
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)
  local console = require('maven.utils.console')
  local plain_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(plain_buf)
  local saved_cwd = vim.uv.cwd()
  vim.uv.chdir(args_root)
  activation.save_trust({ projects = {} })
  activation.set_trust(trusted_dir, true)
  activation.set_trust(denied_dir, false)

  -- Single-dash long -file= spelling is supported by Maven and must be trusted
  -- as the selected target, including from a trusted cwd to a denied target.
  local single_dash_pom = vim.fs.joinpath(denied_dir, 'pom.xml')
  calls = {}
  local single_dash_state = { value = 'PENDING' }
  console.execute_command('mvn', { '-file=' .. single_dash_pom, 'validate' }, true, function(state)
    single_dash_state.value = state
  end)
  check('single-dash -file= denied target not queued', #calls, 0)
  check(
    'single-dash -file= denied target callback fails',
    vim.wait(1000, function()
      return single_dash_state.value == 'FAILED'
    end, 10),
    true
  )
  local single_dash_inv, single_dash_err = maven.resolve_invocation('mvn', {
    '-file=' .. single_dash_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check('single-dash -file= resolves', type(single_dash_inv), 'table')
  check('single-dash -file= no error', single_dash_err, nil)
  check('single-dash -file= selects target', single_dash_inv and single_dash_inv.pom_target, single_dash_pom)
  local single_dash_sep = maven.resolve_invocation('mvn', {
    '-file',
    single_dash_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check('single-dash -file separate resolves', single_dash_sep and single_dash_sep.pom_target, single_dash_pom)
  local attached_f = maven.resolve_invocation('mvn', {
    '-f' .. single_dash_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check('attached -f<path> resolves', attached_f and attached_f.pom_target, single_dash_pom)
  vim.uv.chdir(trusted_dir)
  calls = {}
  local single_dash_trusted_cwd_state = { value = 'PENDING' }
  console.execute_command('mvn', { '-file=../denied/pom.xml', 'validate' }, true, function(state)
    single_dash_trusted_cwd_state.value = state
  end)
  check('single-dash -file= from trusted cwd to denied target not queued', #calls, 0)
  check(
    'single-dash -file= from trusted cwd callback fails',
    vim.wait(1000, function()
      return single_dash_trusted_cwd_state.value == 'FAILED'
    end, 10),
    true
  )
  activation.set_trust(denied_dir, true)
  calls = {}
  console.execute_command('mvn', { '-file=../denied/pom.xml', 'validate' }, true)
  check('single-dash -file= trusted target queued', #calls, 1)
  check('single-dash -file= trusted target cwd preserved', calls[1] and calls[1].cwd, trusted_dir)
  activation.set_trust(denied_dir, false)
  vim.uv.chdir(args_root)

  -- Repeated CLI file options with different targets are ambiguous and fail closed.
  local repeated_state = { value = 'PENDING' }
  calls = {}
  console.execute_command(
    'mvn',
    { '-f', denied_pom, '--file=' .. trusted_pom, 'validate' },
    true,
    function(state)
      repeated_state.value = state
    end
  )
  check('repeated CLI selectors not queued', #calls, 0)
  check(
    'repeated CLI selectors callback fails',
    vim.wait(1000, function()
      return repeated_state.value == 'FAILED'
    end, 10),
    true
  )
  local repeated_inv, repeated_err = maven.resolve_invocation('mvn', {
    '-f',
    denied_pom,
    '--file=' .. trusted_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check('repeated CLI selectors rejected', repeated_inv, nil)
  check(
    'repeated CLI selector error mentions competing selectors',
    type(repeated_err) == 'string' and repeated_err:find('competing', 1, true) ~= nil,
    true
  )
  local same_inv = maven.resolve_invocation('mvn', {
    '-f',
    denied_pom,
    '--file=' .. denied_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check('repeated identical file selector allowed', type(same_inv), 'table')
  check('repeated identical file selector target selected', same_inv and same_inv.pom_target, denied_pom)

  -- MAVEN_ARGS conflicts with CLI and selects the effective POM by itself.
  vim.env.MAVEN_ARGS = '-f ' .. denied_pom
  calls = {}
  local env_conflict_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. trusted_pom, 'validate' }, true, function(state)
    env_conflict_state.value = state
  end)
  check('MAVEN_ARGS conflict with CLI not queued', #calls, 0)
  check(
    'MAVEN_ARGS conflict with CLI callback fails',
    vim.wait(1000, function()
      return env_conflict_state.value == 'FAILED'
    end, 10),
    true
  )
  local _, env_conflict_err = maven.resolve_invocation('mvn', {
    '--file=' .. trusted_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check(
    'MAVEN_ARGS conflict error mentions competing selectors',
    type(env_conflict_err) == 'string' and env_conflict_err:find('competing', 1, true) ~= nil,
    true
  )
  vim.env.MAVEN_ARGS = '-f trusted/pom.xml'
  calls = {}
  local env_single_inv, env_single_err = maven.resolve_invocation('mvn', { 'validate' }, nil, cfg, { ensure_managed = false })
  check('relative MAVEN_ARGS selector resolves', type(env_single_inv), 'table')
  check('relative MAVEN_ARGS selector no error', env_single_err, nil)
  check('relative MAVEN_ARGS selector target resolved from cwd', env_single_inv and env_single_inv.pom_target, trusted_pom)
  check('relative MAVEN_ARGS selector cwd preserved', env_single_inv and env_single_inv.cwd, args_root)
  console.execute_command('mvn', { 'validate' }, true)
  check('trusted relative MAVEN_ARGS selector queued once', #calls, 1)
  check('trusted MAVEN_ARGS console cwd preserved', calls[1] and calls[1].cwd, args_root)
  vim.env.MAVEN_ARGS = nil

  -- .mvn/maven.config is an inherited selector source too.
  local config_path = vim.fs.joinpath(args_root, '.mvn', 'maven.config')
  write_file(config_path, {
    '# project config',
    '-f',
    'denied/pom.xml',
  })
  calls = {}
  local config_denied_state = { value = 'PENDING' }
  console.execute_command('mvn', { 'validate' }, true, function(state)
    config_denied_state.value = state
  end)
  check('untrusted maven.config selector not queued', #calls, 0)
  check(
    'untrusted maven.config selector callback fails',
    vim.wait(1000, function()
      return config_denied_state.value == 'FAILED'
    end, 10),
    true
  )
  local config_inv, config_err = maven.resolve_invocation('mvn', { 'validate' }, nil, cfg, { ensure_managed = false })
  check('maven.config selector resolves', type(config_inv), 'table')
  check('maven.config selector no error', config_err, nil)
  check('maven.config relative selector target', config_inv and config_inv.pom_target, denied_pom)
  check('maven.config relative selector cwd', config_inv and config_inv.cwd, args_root)
  activation.set_trust(denied_dir, true)
  activation.set_trust(args_root, true)
  calls = {}
  console.execute_command('mvn', { 'validate' }, true)
  check('trusted maven.config selector queued once', #calls, 1)
  check('trusted maven.config console cwd preserved', calls[1] and calls[1].cwd, args_root)
  local config_inv_trusted = maven.resolve_invocation('mvn', { 'validate' }, nil, cfg, { ensure_managed = false })
  check('maven.config owner recorded', config_inv_trusted and config_inv_trusted.config_owner, args_root)

  -- .mvn/maven.config competing with an explicit CLI selector fails closed.
  calls = {}
  local config_conflict_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. trusted_pom, 'validate' }, true, function(state)
    config_conflict_state.value = state
  end)
  check('maven.config conflict with CLI not queued', #calls, 0)
  check(
    'maven.config conflict with CLI callback fails',
    vim.wait(1000, function()
      return config_conflict_state.value == 'FAILED'
    end, 10),
    true
  )
  local _, config_conflict_err = maven.resolve_invocation('mvn', {
    '--file=' .. trusted_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check(
    'maven.config conflict error mentions competing selectors',
    type(config_conflict_err) == 'string' and config_conflict_err:find('competing', 1, true) ~= nil,
    true
  )

  -- MAVEN_BASEDIR points Maven at the .mvn directory even from another cwd.
  vim.env.MAVEN_BASEDIR = args_root
  calls = {}
  local basedir_inv, basedir_err = maven.resolve_invocation('mvn', { 'validate' }, nil, cfg, { ensure_managed = false })
  check('MAVEN_BASEDIR config selector resolves', type(basedir_inv), 'table')
  check('MAVEN_BASEDIR config selector no error', basedir_err, nil)
  check('MAVEN_BASEDIR config selector target', basedir_inv and basedir_inv.pom_target, denied_pom)
  vim.env.MAVEN_BASEDIR = nil

  vim.uv.chdir(saved_cwd)
  vim.api.nvim_buf_delete(plain_buf, { force = true })
  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_maven_config_owner_trust()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local fake_mvn = vim.fs.joinpath(tmp, 'config-owner-mvn')
  write_executable(fake_mvn, { '#!/bin/sh', 'exit 0' })
  local jdk21 = make_fake_jdk('maven-owner-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    maven = { executable = fake_mvn },
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local calls = {}
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)
  local console = require('maven.utils.console')
  local plain_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(plain_buf)
  local saved_cwd = vim.uv.cwd()
  vim.env.MAVEN_ARGS = nil
  vim.env.MAVEN_BASEDIR = nil

  -- A trusted nested project under an explicitly denied parent whose .mvn
  -- config is inherited must be refused: parent supplies Maven configuration.
  local parent = touch_dir(vim.fs.joinpath(tmp, 'maven-config-owner-parent'))
  local child = touch_dir(vim.fs.joinpath(parent, 'nested'))
  write_file(vim.fs.joinpath(child, 'pom.xml'), { '<project><modelVersion>4.0.0</modelVersion></project>' })
  write_file(vim.fs.joinpath(parent, '.mvn', 'maven.config'), {
    '-Dconfig.owner=parent',
  })
  local child_pom = vim.fs.joinpath(child, 'pom.xml')
  activation.save_trust({ projects = {} })
  activation.set_trust(child, true)
  activation.set_trust(parent, false)
  calls = {}
  local inherited_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. child_pom, 'validate' }, true, function(state)
    inherited_state.value = state
  end)
  check('inherited .mvn parent denied target not queued', #calls, 0)
  check(
    'inherited .mvn parent denied callback fails',
    vim.wait(1000, function()
      return inherited_state.value == 'FAILED'
    end, 10),
    true
  )
  local inherited_inv, inherited_err = maven.resolve_invocation('mvn', {
    '--file=' .. child_pom,
    'validate',
  }, nil, cfg, { ensure_managed = false })
  check('inherited .mvn invocation resolves', type(inherited_inv), 'table')
  check('inherited .mvn invocation no error', inherited_err, nil)
  check('inherited .mvn config owner recorded', inherited_inv and inherited_inv.config_owner, parent)
  activation.set_trust(parent, true)
  calls = {}
  console.execute_command('mvn', { '--file=' .. child_pom, 'validate' }, true)
  check('inherited .mvn parent trusted target queued', #calls, 1)

  -- A .mvn directory with JVM/extension configuration but no maven.config is
  -- still an effective configuration owner.
  local ext_parent = touch_dir(vim.fs.joinpath(tmp, 'maven-config-owner-ext'))
  local ext_child = touch_dir(vim.fs.joinpath(ext_parent, 'nested'))
  write_file(vim.fs.joinpath(ext_child, 'pom.xml'), { '<project><modelVersion>4.0.0</modelVersion></project>' })
  write_file(vim.fs.joinpath(ext_parent, '.mvn', 'jvm.config'), { '-Xmx512m' })
  local ext_pom = vim.fs.joinpath(ext_child, 'pom.xml')
  activation.save_trust({ projects = {} })
  activation.set_trust(ext_child, true)
  activation.set_trust(ext_parent, false)
  calls = {}
  local ext_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. ext_pom, 'validate' }, true, function(state)
    ext_state.value = state
  end)
  check('.mvn jvm/extensions owner denied target not queued', #calls, 0)
  check(
    '.mvn jvm/extensions owner denied callback fails',
    vim.wait(1000, function()
      return ext_state.value == 'FAILED'
    end, 10),
    true
  )
  local ext_inv = maven.resolve_invocation('mvn', { '--file=' .. ext_pom, 'validate' }, nil, cfg, {
    ensure_managed = false,
  })
  check('.mvn directory owner recorded without config file', ext_inv and ext_inv.config_owner, ext_parent)

  -- Explicit MAVEN_BASEDIR selects the configuration owner too.
  local basedir_parent = touch_dir(vim.fs.joinpath(tmp, 'maven-config-owner-basedir'))
  local basedir_child = touch_dir(vim.fs.joinpath(tmp, 'maven-config-owner-basedir-child'))
  write_file(vim.fs.joinpath(basedir_child, 'pom.xml'), { '<project><modelVersion>4.0.0</modelVersion></project>' })
  write_file(vim.fs.joinpath(basedir_parent, '.mvn', 'maven.config'), { '-Dconfig.owner=basedir' })
  local basedir_pom = vim.fs.joinpath(basedir_child, 'pom.xml')
  activation.save_trust({ projects = {} })
  activation.set_trust(basedir_child, true)
  activation.set_trust(basedir_parent, false)
  vim.env.MAVEN_BASEDIR = basedir_parent
  calls = {}
  local basedir_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. basedir_pom, 'validate' }, true, function(state)
    basedir_state.value = state
  end)
  check('MAVEN_BASEDIR denied config owner target not queued', #calls, 0)
  check(
    'MAVEN_BASEDIR denied config owner callback fails',
    vim.wait(1000, function()
      return basedir_state.value == 'FAILED'
    end, 10),
    true
  )
  local basedir_inv = maven.resolve_invocation('mvn', { '--file=' .. basedir_pom, 'validate' }, nil, cfg, {
    ensure_managed = false,
  })
  check('MAVEN_BASEDIR config owner recorded', basedir_inv and basedir_inv.config_owner, basedir_parent)
  activation.set_trust(basedir_parent, true)
  calls = {}
  console.execute_command('mvn', { '--file=' .. basedir_pom, 'validate' }, true)
  check('MAVEN_BASEDIR trusted config owner queued', #calls, 1)
  vim.env.MAVEN_BASEDIR = nil

  vim.uv.chdir(saved_cwd)
  vim.api.nvim_buf_delete(plain_buf, { force = true })
  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_symlink_trust_owners()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local fake_mvn = vim.fs.joinpath(tmp, 'symlink-mvn')
  write_executable(fake_mvn, { '#!/bin/sh', 'exit 0' })
  local jdk21 = make_fake_jdk('maven-symlink-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    maven = { executable = fake_mvn },
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local calls = {}
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)
  local console = require('maven.utils.console')
  local plain_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(plain_buf)
  local saved_cwd = vim.uv.cwd()
  vim.env.MAVEN_ARGS = nil
  vim.env.MAVEN_BASEDIR = nil

  -- Alternate POM symlink from a trusted directory to an explicitly denied
  -- real POM must be refused based on the real target owner.
  local trusted_link_dir = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-trusted'))
  local denied_real_dir = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-denied'))
  local denied_real_pom = vim.fs.joinpath(denied_real_dir, 'real-pom.xml')
  write_file(denied_real_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  local linked_pom = vim.fs.joinpath(trusted_link_dir, 'linked-pom.xml')
  vim.uv.fs_symlink(denied_real_pom, linked_pom)
  activation.save_trust({ projects = {} })
  activation.set_trust(trusted_link_dir, true)
  activation.set_trust(denied_real_dir, false)
  calls = {}
  local pom_link_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. linked_pom, 'validate' }, true, function(state)
    pom_link_state.value = state
  end)
  check('symlinked POM denied real owner not queued', #calls, 0)
  check(
    'symlinked POM denied real owner callback fails',
    vim.wait(1000, function()
      return pom_link_state.value == 'FAILED'
    end, 10),
    true
  )
  local pom_link_inv = maven.resolve_invocation('mvn', { '--file=' .. linked_pom, 'validate' }, nil, cfg, {
    ensure_managed = false,
  })
  check('symlinked POM logical owner recorded', pom_link_inv and pom_link_inv.pom_owner, trusted_link_dir)
  check(
    'symlinked POM real owner resolved',
    pom_link_inv and pom_link_inv.pom_real_owner,
    activation.canonical(denied_real_dir)
  )
  activation.set_trust(denied_real_dir, true)
  calls = {}
  console.execute_command('mvn', { '--file=' .. linked_pom, 'validate' }, true)
  check('symlinked POM trusted real owner queued', #calls, 1)

  -- .mvn directory symlink from a trusted project to an explicitly denied real
  -- configuration project must be refused based on the real config owner.
  local denied_mvn_project = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-mvn-denied'))
  write_file(vim.fs.joinpath(denied_mvn_project, '.mvn', 'maven.config'), { '-Dconfig.owner=symlink' })
  write_file(vim.fs.joinpath(denied_mvn_project, '.mvn', 'jvm.config'), { '-Xmx512m' })
  local trusted_mvn_project = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-mvn-trusted'))
  local trusted_mvn_pom = vim.fs.joinpath(trusted_mvn_project, 'pom.xml')
  write_file(trusted_mvn_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  vim.uv.fs_symlink(vim.fs.joinpath(denied_mvn_project, '.mvn'), vim.fs.joinpath(trusted_mvn_project, '.mvn'), {
    dir = true,
  })
  activation.save_trust({ projects = {} })
  activation.set_trust(trusted_mvn_project, true)
  activation.set_trust(denied_mvn_project, false)
  calls = {}
  local mvn_link_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. trusted_mvn_pom, 'validate' }, true, function(state)
    mvn_link_state.value = state
  end)
  check('symlinked .mvn denied real owner not queued', #calls, 0)
  check(
    'symlinked .mvn denied real owner callback fails',
    vim.wait(1000, function()
      return mvn_link_state.value == 'FAILED'
    end, 10),
    true
  )
  local mvn_link_inv = maven.resolve_invocation('mvn', { '--file=' .. trusted_mvn_pom, 'validate' }, nil, cfg, {
    ensure_managed = false,
  })
  check('symlinked .mvn logical config owner recorded', mvn_link_inv and mvn_link_inv.config_owner, trusted_mvn_project)
  check(
    'symlinked .mvn real config owner resolved',
    mvn_link_inv and vim.tbl_contains(mvn_link_inv.config_real_owners or {}, activation.canonical(denied_mvn_project)),
    true
  )
  activation.set_trust(denied_mvn_project, true)
  calls = {}
  console.execute_command('mvn', { '--file=' .. trusted_mvn_pom, 'validate' }, true)
  check('symlinked .mvn trusted real owner queued', #calls, 1)

  -- A .mvn symlink pointing to an arbitrarily named denied config directory is
  -- also gated by the real directory owner.
  local denied_config_dir = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-config-denied'))
  write_file(vim.fs.joinpath(denied_config_dir, 'maven.config'), { '-Dconfig.owner=arbitrary-link' })
  local trusted_cfg_project = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-config-trusted'))
  local trusted_cfg_pom = vim.fs.joinpath(trusted_cfg_project, 'pom.xml')
  write_file(trusted_cfg_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  vim.uv.fs_symlink(denied_config_dir, vim.fs.joinpath(trusted_cfg_project, '.mvn'), { dir = true })
  activation.save_trust({ projects = {} })
  activation.set_trust(trusted_cfg_project, true)
  activation.set_trust(denied_config_dir, false)
  calls = {}
  local cfg_link_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. trusted_cfg_pom, 'validate' }, true, function(state)
    cfg_link_state.value = state
  end)
  check('symlinked arbitrary .mvn config dir not queued', #calls, 0)
  check(
    'symlinked arbitrary .mvn config dir callback fails',
    vim.wait(1000, function()
      return cfg_link_state.value == 'FAILED'
    end, 10),
    true
  )
  local cfg_link_inv = maven.resolve_invocation('mvn', { '--file=' .. trusted_cfg_pom, 'validate' }, nil, cfg, {
    ensure_managed = false,
  })
  check(
    'symlinked arbitrary .mvn config real owner recorded',
    cfg_link_inv and vim.tbl_contains(cfg_link_inv.config_real_owners or {}, activation.canonical(denied_config_dir)),
    true
  )

  -- Default pom.xml symlink to an explicitly denied directory must be gated
  -- through the actual descriptor owner.
  local default_trusted = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-default-trusted'))
  local default_denied = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-default-denied'))
  local default_denied_pom = vim.fs.joinpath(default_denied, 'real-pom.xml')
  write_file(default_denied_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  write_file(vim.fs.joinpath(default_trusted, 'src', 'Main.java'), { 'class Main {}' })
  local default_trusted_pom = vim.fs.joinpath(default_trusted, 'pom.xml')
  vim.uv.fs_symlink(default_denied_pom, default_trusted_pom)
  activation.save_trust({ projects = {} })
  activation.set_trust(default_trusted, true)
  activation.set_trust(default_denied, false)
  local default_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(default_buf, vim.fs.joinpath(default_trusted, 'src', 'Main.java'))
  vim.api.nvim_set_current_buf(default_buf)
  calls = {}
  local default_pom_state = { value = 'PENDING' }
  console.execute_command('mvn', { 'validate' }, true, function(state)
    default_pom_state.value = state
  end)
  check('default symlinked POM denied real owner not queued', #calls, 0)
  check(
    'default symlinked POM denied real owner callback fails',
    vim.wait(1000, function()
      return default_pom_state.value == 'FAILED'
    end, 10),
    true
  )
  local default_pom_inv = maven.resolve_invocation('mvn', { 'validate' }, nil, cfg, { ensure_managed = false })
  check('default symlinked POM descriptor recorded', default_pom_inv and default_pom_inv.pom_descriptor, default_trusted_pom)
  check(
    'default symlinked POM real owner recorded',
    default_pom_inv and default_pom_inv.pom_real_owner,
    activation.canonical(default_denied)
  )
  activation.set_trust(default_denied, true)
  calls = {}
  console.execute_command('mvn', { 'validate' }, true)
  check('default symlinked POM trusted real owner queued', #calls, 1)
  vim.api.nvim_set_current_buf(plain_buf)
  vim.api.nvim_buf_delete(default_buf, { force = true })

  -- Directory selector `-f .` resolves to the selected directory's pom.xml
  -- descriptor, whose symlink target owner must also be trusted.
  local dir_trusted = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-dir-trusted'))
  local dir_denied = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-dir-denied'))
  local dir_denied_pom = vim.fs.joinpath(dir_denied, 'real-pom.xml')
  write_file(dir_denied_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  local dir_trusted_pom = vim.fs.joinpath(dir_trusted, 'pom.xml')
  vim.uv.fs_symlink(dir_denied_pom, dir_trusted_pom)
  activation.save_trust({ projects = {} })
  activation.set_trust(dir_trusted, true)
  activation.set_trust(dir_denied, false)
  vim.uv.chdir(dir_trusted)
  calls = {}
  local dir_pom_state = { value = 'PENDING' }
  console.execute_command('mvn', { '-f', '.', 'validate' }, true, function(state)
    dir_pom_state.value = state
  end)
  check('directory-selected symlinked POM denied real owner not queued', #calls, 0)
  check(
    'directory-selected symlinked POM denied real owner callback fails',
    vim.wait(1000, function()
      return dir_pom_state.value == 'FAILED'
    end, 10),
    true
  )
  local dir_pom_inv = maven.resolve_invocation('mvn', { '-f', '.', 'validate' }, nil, cfg, {
    ensure_managed = false,
  })
  check(
    'directory-selected descriptor recorded',
    dir_pom_inv and dir_pom_inv.pom_descriptor,
    vim.fs.joinpath(dir_trusted, 'pom.xml')
  )
  check(
    'directory-selected symlinked POM real owner recorded',
    dir_pom_inv and dir_pom_inv.pom_real_owner,
    activation.canonical(dir_denied)
  )
  activation.set_trust(dir_denied, true)
  calls = {}
  console.execute_command('mvn', { '-f', '.', 'validate' }, true)
  check('directory-selected symlinked POM trusted real owner queued', #calls, 1)
  vim.uv.chdir(saved_cwd)

  -- Selected project mvnw symlink target owner is gated separately from the
  -- logical wrapper directory; configured global executables keep precedence.
  local wrapper_trusted = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-wrapper-trusted'))
  local wrapper_denied = touch_dir(vim.fs.joinpath(tmp, 'maven-symlink-wrapper-denied'))
  local wrapper_trusted_pom = vim.fs.joinpath(wrapper_trusted, 'pom.xml')
  write_file(wrapper_trusted_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  write_executable(vim.fs.joinpath(wrapper_denied, 'mvnw'), { '#!/bin/sh', 'exit 0' })
  local wrapper_link = vim.fs.joinpath(wrapper_trusted, 'mvnw')
  vim.uv.fs_symlink(vim.fs.joinpath(wrapper_denied, 'mvnw'), wrapper_link)
  local wrapper_cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  maven.setup(wrapper_cfg)
  activation.save_trust({ projects = {} })
  activation.set_trust(wrapper_trusted, true)
  activation.set_trust(wrapper_denied, false)
  calls = {}
  local wrapper_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. wrapper_trusted_pom, 'validate' }, true, function(state)
    wrapper_state.value = state
  end)
  check('symlinked mvnw denied target owner not queued', #calls, 0)
  check(
    'symlinked mvnw denied target owner callback fails',
    vim.wait(1000, function()
      return wrapper_state.value == 'FAILED'
    end, 10),
    true
  )
  local wrapper_inv = maven.resolve_invocation('mvn', {
    '--file=' .. wrapper_trusted_pom,
    'validate',
  }, nil, wrapper_cfg, { ensure_managed = false })
  check(
    'symlinked mvnw real target owner recorded',
    wrapper_inv and wrapper_inv.wrapper_real_owner,
    activation.canonical(wrapper_denied)
  )
  activation.set_trust(wrapper_denied, true)
  calls = {}
  console.execute_command('mvn', { '--file=' .. wrapper_trusted_pom, 'validate' }, true)
  check('symlinked mvnw trusted target owner queued', #calls, 1)
  local wrapper_launcher = calls[1] and read_text(calls[1].command) or ''
  check('symlinked mvnw launcher uses project wrapper', wrapper_launcher:find(wrapper_link, 1, true) ~= nil, true)

  activation.set_trust(wrapper_denied, false)
  local global_mvn = vim.fs.joinpath(tmp, 'symlink-global-mvn')
  write_executable(global_mvn, { '#!/bin/sh', 'exit 0' })
  local global_cfg = config.resolve({
    profile = 'full',
    maven = { executable = global_mvn },
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  maven.setup(global_cfg)
  calls = {}
  console.execute_command('mvn', { '--file=' .. wrapper_trusted_pom, 'validate' }, true)
  check('configured global Maven executable keeps precedence over symlinked mvnw', #calls, 1)
  local global_inv = maven.resolve_invocation('mvn', {
    '--file=' .. wrapper_trusted_pom,
    'validate',
  }, nil, global_cfg, { ensure_managed = false })
  check('configured global Maven executable selected', global_inv and global_inv.executable, global_mvn)
  check('configured global executable does not gate unused wrapper target', global_inv and global_inv.wrapper_real_owner, nil)
  local global_launcher = calls[1] and read_text(calls[1].command) or ''
  check('global Maven launcher uses configured executable', global_launcher:find(global_mvn, 1, true) ~= nil, true)

  -- Default-POM trust for an explicit Maven cwd must use that cwd's descriptor,
  -- not the discovered reactor root's pom.xml.
  local module_aggregator = touch_dir(vim.fs.joinpath(tmp, 'maven-module-cwd-aggregator'))
  local module_dir = touch_dir(vim.fs.joinpath(module_aggregator, 'app'))
  local module_denied = touch_dir(vim.fs.joinpath(tmp, 'maven-module-cwd-denied'))
  write_file(vim.fs.joinpath(module_aggregator, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion><modules><module>app</module></modules></project>',
  })
  local module_denied_pom = vim.fs.joinpath(module_denied, 'real-module-pom.xml')
  write_file(module_denied_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  local module_pom = vim.fs.joinpath(module_dir, 'pom.xml')
  vim.uv.fs_symlink(module_denied_pom, module_pom)
  activation.save_trust({ projects = {} })
  activation.set_trust(module_aggregator, true)
  activation.set_trust(module_denied, false)
  calls = {}
  local module_state = { value = 'PENDING' }
  console.execute_command('mvn', { 'validate' }, true, function(state)
    module_state.value = state
  end, module_dir)
  check('module-cwd default linked POM denied checkout not queued', #calls, 0)
  check(
    'module-cwd default linked POM denied checkout callback fails',
    vim.wait(1000, function()
      return module_state.value == 'FAILED'
    end, 10),
    true
  )
  local module_inv = maven.resolve_invocation('mvn', { 'validate' }, module_dir, cfg, {
    ensure_managed = false,
  })
  check('module-cwd keeps reactor project root', module_inv and module_inv.project and module_inv.project.root, module_aggregator)
  check('module-cwd default descriptor derived from launch cwd', module_inv and module_inv.pom_descriptor, module_pom)
  check('module-cwd logical POM owner is module cwd', module_inv and module_inv.pom_owner, module_dir)
  check(
    'module-cwd linked descriptor real owner recorded',
    module_inv and module_inv.pom_real_owner,
    activation.canonical(module_denied)
  )
  activation.set_trust(module_denied, true)
  calls = {}
  console.execute_command('mvn', { 'validate' }, true, nil, module_dir)
  check('module-cwd default linked POM trusted checkout queued', #calls, 1)
  check('module-cwd console launch cwd preserved', calls[1] and calls[1].cwd, module_dir)

  -- A denied parent-supplied mvnw is ignored when an explicit global Maven
  -- executable wins by precedence; it is gated when the wrapper is selected.
  local inherited_parent = touch_dir(vim.fs.joinpath(tmp, 'maven-inherited-wrapper-parent'))
  local inherited_child = touch_dir(vim.fs.joinpath(inherited_parent, 'service'))
  local inherited_pom = vim.fs.joinpath(inherited_child, 'pom.xml')
  write_file(inherited_pom, { '<project><modelVersion>4.0.0</modelVersion></project>' })
  local inherited_wrapper = vim.fs.joinpath(inherited_parent, 'mvnw')
  write_executable(inherited_wrapper, { '#!/bin/sh', 'exit 0' })
  activation.save_trust({ projects = {} })
  activation.set_trust(inherited_child, true)
  activation.set_trust(inherited_parent, false)
  maven.setup(global_cfg)
  calls = {}
  console.execute_command('mvn', { '--file=' .. inherited_pom, 'validate' }, true)
  check('global Maven overrides denied inherited wrapper checkout', #calls, 1)
  local inherited_global_inv = maven.resolve_invocation('mvn', {
    '--file=' .. inherited_pom,
    'validate',
  }, nil, global_cfg, { ensure_managed = false })
  check('global Maven selected over inherited wrapper', inherited_global_inv and inherited_global_inv.executable, global_mvn)
  check('unused inherited wrapper logical owner not recorded', inherited_global_inv and inherited_global_inv.wrapper_owner, nil)
  check('unused inherited wrapper real owner not recorded', inherited_global_inv and inherited_global_inv.wrapper_real_owner, nil)
  maven.setup(wrapper_cfg)
  calls = {}
  local inherited_wrapper_state = { value = 'PENDING' }
  console.execute_command('mvn', { '--file=' .. inherited_pom, 'validate' }, true, function(state)
    inherited_wrapper_state.value = state
  end)
  check('selected inherited wrapper from denied checkout not queued', #calls, 0)
  check(
    'selected inherited wrapper from denied checkout callback fails',
    vim.wait(1000, function()
      return inherited_wrapper_state.value == 'FAILED'
    end, 10),
    true
  )
  local inherited_wrapper_inv = maven.resolve_invocation('mvn', {
    '--file=' .. inherited_pom,
    'validate',
  }, nil, wrapper_cfg, { ensure_managed = false })
  check('selected inherited wrapper logical owner recorded', inherited_wrapper_inv and inherited_wrapper_inv.wrapper_owner, inherited_parent)
  check(
    'selected inherited wrapper real owner recorded',
    inherited_wrapper_inv and inherited_wrapper_inv.wrapper_real_owner,
    activation.canonical(inherited_parent)
  )

  vim.uv.chdir(saved_cwd)
  vim.api.nvim_buf_delete(plain_buf, { force = true })
  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_parked_buffer_context()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local fake_mvn = vim.fs.joinpath(tmp, 'buffer-context-mvn')
  write_executable(fake_mvn, { '#!/bin/sh', 'exit 0' })
  local jdk21 = make_fake_jdk('maven-buffer-context-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    maven = { executable = fake_mvn },
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local saved_cwd = vim.uv.cwd()
  vim.env.MAVEN_ARGS = nil
  vim.env.MAVEN_BASEDIR = nil
  local project_a = touch_dir(vim.fs.joinpath(tmp, 'maven-buffer-context-a'))
  local project_b = touch_dir(vim.fs.joinpath(tmp, 'maven-buffer-context-b'))
  write_file(vim.fs.joinpath(project_a, 'pom.xml'), { '<project><modelVersion>4.0.0</modelVersion></project>' })
  write_file(vim.fs.joinpath(project_b, 'pom.xml'), { '<project><modelVersion>4.0.0</modelVersion></project>' })
  local java_a = vim.fs.joinpath(project_a, 'src', 'Main.java')
  local java_b = vim.fs.joinpath(project_b, 'src', 'Main.java')
  write_file(java_a, { 'class Main {}' })
  write_file(java_b, { 'class Main {}' })
  activation.save_trust({ projects = {} })
  activation.set_trust(project_a, true)
  activation.set_trust(project_b, true)
  local calls = {}
  local finishes = {}
  package.loaded['maven.utils.console'] = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        cwd = cwd,
      }
      finishes[#finishes + 1] = callback
      callback('STARTED')
    end,
  }
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)
  local console = require('maven.utils.console')
  local buf_a = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf_a, java_a)
  local buf_b = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf_b, java_b)
  vim.api.nvim_set_current_buf(buf_a)
  vim.uv.chdir(tmp)
  local first_states = {}
  local second_states = {}
  console.execute_command('mvn', { 'validate' }, true, function(state)
    first_states[#first_states + 1] = state
  end)
  check('buffer context first command starts in project A', calls[1] and calls[1].cwd, project_a)
  console.execute_command('mvn', { 'validate' }, true, function(state)
    second_states[#second_states + 1] = state
  end)
  check('buffer context second command parked', #calls, 1)
  check('buffer context second pending', second_states[1], 'PENDING')
  vim.api.nvim_set_current_buf(buf_b)
  finishes[1]('SUCCEED')
  local second_started = vim.wait(1000, function()
    return #calls >= 2
  end, 10)
  check('buffer context parked command dispatches after switch', second_started, true)
  check('buffer context parked command keeps project A cwd', calls[2] and calls[2].cwd, project_a)
  check('buffer context parked command did not switch to project B', calls[2] and calls[2].cwd ~= project_b, true)
  if finishes[2] then
    finishes[2]('SUCCEED')
  end
  check(
    'buffer context parked command completes',
    vim.wait(1000, function()
      return second_states[#second_states] == 'SUCCEED'
    end, 10),
    true
  )
  vim.uv.chdir(saved_cwd)
  vim.api.nvim_buf_delete(buf_a, { force = true })
  vim.api.nvim_buf_delete(buf_b, { force = true })
  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_goal_context_and_plain_cwd()
  local saved_console = package.loaded['maven.utils.console']
  local saved_config = package.loaded['maven.config']
  local saved_maven = package.loaded['maven']
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-context-project'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><modules><module>app</module></modules></project>',
  })
  local app = touch_dir(vim.fs.joinpath(root, 'app'))
  write_file(vim.fs.joinpath(app, 'pom.xml'), { '<project></project>' })
  local java_file = vim.fs.joinpath(app, 'src', 'Main.java')
  write_file(java_file, { 'class Main {}' })
  local parent_marker = vim.fs.joinpath(tmp, 'maven-parent-marker.txt')
  local child_marker = vim.fs.joinpath(tmp, 'maven-child-marker.txt')
  write_executable(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
    "printf 'PARENT:%s\\n' \"$*\" > '" .. parent_marker .. "'",
  })
  local child_wrapper = vim.fs.joinpath(app, 'mvnw')
  write_executable(child_wrapper, {
    '#!/bin/sh',
    "printf 'CHILD:%s\\nPWD=%s\\n' \"$*\" \"$PWD\" > '" .. child_marker .. "'",
  })
  activation.set_trust(root, true)
  activation.set_trust(app, true)
  local jdk21 = make_fake_jdk('maven-context-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  local calls = {}
  local stub_console = {
    execute_command = function(command, args, show_output, callback, cwd)
      calls[#calls + 1] = {
        command = command,
        args = args,
        show_output = show_output,
        callback = callback,
        cwd = cwd,
      }
    end,
  }
  package.loaded['maven.utils.console'] = stub_console
  package.loaded['maven.config'] = {
    options = { mvn_executable = 'mvn', default_arguments_view = { arguments = {} } },
  }
  package.loaded['maven'] = {
    setup = function() end,
    toggle_projects_view = function() end,
    show_execution_view = function() end,
  }
  maven.setup(cfg)

  -- run_goal selects the child module wrapper from the editor context; it must
  -- remain selected even though the queued Maven command targets the reactor POM.
  local ok_console = maven.run_goal('validate', { path = java_file })
  check('context run_goal console queued', ok_console, true)
  check('context run_goal console called once', #calls, 1)
  check('context console cwd is reactor root', calls[1] and calls[1].cwd, root)
  check(
    'context console args use reactor POM',
    calls[1] and vim.tbl_contains(calls[1].args, '--file=' .. vim.fs.joinpath(root, 'pom.xml')),
    true
  )
  local console_launcher = calls[1] and read_text(calls[1].command) or ''
  check(
    'console preserves selected child wrapper instead of parent wrapper',
    console_launcher:find(child_wrapper, 1, true) ~= nil
      and console_launcher:find(vim.fs.joinpath(root, 'mvnw') .. '\n', 1, true) == nil,
    true
  )

  -- The direct fallback must execute the same child wrapper.
  package.loaded['maven.utils.console'] = nil
  maven.setup(cfg)
  vim.fn.delete(parent_marker)
  vim.fn.delete(child_marker)
  local direct_state = { value = 'PENDING' }
  local ok_direct = maven.run_goal('validate', {
    path = java_file,
    silent = true,
    callback = function(result)
      direct_state.value = result
    end,
  })
  check('context direct goal starts', ok_direct, true)
  check(
    'context direct goal finishes',
    vim.wait(10000, function()
      return direct_state.value ~= 'PENDING'
    end, 25),
    true
  )
  check('context direct goal succeeds', direct_state.value, 'SUCCEED')
  check('context direct goal did not execute parent wrapper', vim.fn.filereadable(parent_marker), 0)
  local child_text = read_text(child_marker) or ''
  check('context direct goal executed child wrapper', child_text:find('--file=' .. vim.fs.joinpath(root, 'pom.xml'), 1, true) ~= nil, true)
  check('context direct goal ran in reactor root', child_text:find('PWD=' .. root, 1, true) ~= nil, true)

  -- A console call from a plain directory with no POM or explicit cwd must keep
  -- the editor's working directory rather than moving to its parent.
  package.loaded['maven.utils.console'] = stub_console
  local plain_dir = touch_dir(vim.fs.joinpath(tmp, 'maven-plain-cwd'))
  local plain_mvn = vim.fs.joinpath(tmp, 'plain-mvn')
  write_executable(plain_mvn, { '#!/bin/sh', 'exit 0' })
  local plain_cfg = config.resolve({
    profile = 'full',
    maven = { executable = plain_mvn },
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  maven.setup(plain_cfg)
  local plain_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(plain_buf)
  local saved_cwd = vim.uv.cwd()
  vim.uv.chdir(plain_dir)
  calls = {}
  require('maven.utils.console').execute_command('mvn', { '--version' }, true)
  check('plain directory console queued once', #calls, 1)
  check('plain directory console preserves editor cwd', calls[1] and calls[1].cwd, plain_dir)
  local plain_invocation = maven.resolve_invocation('mvn', { '--version' }, nil, plain_cfg, {
    ensure_managed = false,
    jdk_opts = {
      dirs = { jdk21 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    },
  })
  check('plain directory invocation preserves editor cwd', plain_invocation and plain_invocation.cwd, plain_dir)
  vim.uv.chdir(saved_cwd)
  vim.api.nvim_buf_delete(plain_buf, { force = true })

  package.loaded['maven.utils.console'] = saved_console
  package.loaded['maven.config'] = saved_config
  package.loaded['maven'] = saved_maven
end

local function test_managed_maven_install()
  local saved_data = vim.env.XDG_DATA_HOME
  local saved_path = vim.env.PATH
  local tar_bin = vim.fn.exepath('tar')
  local data_home = vim.fs.joinpath(tmp, 'managed-maven-data')
  vim.env.XDG_DATA_HOME = data_home

  local src_root = touch_dir(vim.fs.joinpath(tmp, 'managed-maven-src'))
  local top = 'apache-maven-3.9.11-test'
  local mvn_path = vim.fs.joinpath(src_root, top, 'bin', 'mvn')
  write_executable(mvn_path, { '#!/bin/sh', 'exit 0' })
  local archive = vim.fs.joinpath(tmp, 'apache-maven-3.9.11-test-bin.tar.gz')
  local tar = vim.system({ tar_bin, '-czf', archive, '-C', src_root, top }, { text = true }):wait()
  check('managed Maven fixture archive created', tar.code, 0)
  local sha512 = download.compute_checksum(archive, 'sha512')
  check('managed Maven fixture checksum computed', sha512 and #sha512, 128)
  -- Keep the real archive tools available without finding a system Maven.
  local tools_dir = touch_dir(vim.fs.joinpath(tmp, 'managed-maven-tools'))
  for _, name in ipairs({ 'tar', 'gzip', 'shasum', 'sha512sum', 'openssl', 'perl' }) do
    local executable = vim.fn.exepath(name)
    if executable ~= '' then
      assert(vim.uv.fs_symlink(executable, vim.fs.joinpath(tools_dir, name)))
    end
  end
  vim.env.PATH = tools_dir

  local paths = state.ensure_data_dirs()
  local cached = vim.fs.joinpath(paths.downloads, 'apache-maven-3.9.11-test-bin.tar.gz')
  local src_fd = io.open(archive, 'rb')
  local dst_fd = io.open(cached, 'wb')
  dst_fd:write(src_fd:read('*a'))
  dst_fd:close()
  src_fd:close()
  local cfg = {
    auto_install = true,
    features = { maven = true },
    maven = { auto_install = true },
  }
  check('needs_managed_install true when no maven available', maven.needs_managed_install(cfg), true)
  local transport_calls = 0
  local installed, err = maven.ensure_managed(cfg, {
    version = '3.9.11-test',
    url = 'https://example.test/apache-maven-3.9.11-test-bin.tar.gz',
    sha512 = sha512,
    no_head = true,
    transport = function()
      transport_calls = transport_calls + 1
      return nil, 'cached Maven archive must be reused'
    end,
    http_text = function()
      return nil, 'network must not be used for cached Maven archive'
    end,
  })
  check('ensure_managed installs from cached archive', type(installed), 'table')
  check('ensure_managed no error', err, nil)
  check('ensure_managed installed flag', installed and installed.installed, true)
  check('ensure_managed source managed', installed and installed.source, 'managed (3.9.11-test)')
  check('ensure_managed executable exists', installed and vim.fn.executable(installed.executable), 1)
  check('ensure_managed records version', installed and installed.version, '3.9.11-test')
  check('ensure_managed cached archive used', transport_calls, 0)
  local manifest = require('netbeans_lsp.manifest').load()
  check('managed Maven manifest current', manifest.maven and manifest.maven.current, '3.9.11-test')
  check(
    'managed Maven manifest entry executable',
    manifest.maven and manifest.maven.installed and manifest.maven.installed['3.9.11-test'].executable,
    installed and installed.executable
  )
  local found = maven.find_managed({ version = '3.9.11-test' })
  check('managed Maven found after install', found and found.executable, installed and installed.executable)
  local cached_again, cached_err = maven.ensure_managed(cfg, {
    version = '3.9.11-test',
    url = 'https://example.test/apache-maven-3.9.11-test-bin.tar.gz',
    sha512 = sha512,
    transport = function()
      error('must not download when managed Maven exists')
    end,
  })
  check('ensure_managed reuses installed Maven', cached_again and cached_again.executable, installed and installed.executable)
  check('ensure_managed reuse no error', cached_err, nil)
  check('ensure_managed reuse cached flag', cached_again and cached_again.cached, true)
  check('ensure_managed reuse installed false', cached_again and cached_again.installed, false)
  check('needs_managed_install false after install', maven.needs_managed_install(cfg), false)
  check('needs_managed_install false when maven disabled', maven.needs_managed_install({
    features = { maven = false },
    maven = {},
  }), false)
  check('needs_managed_install false with explicit executable', maven.needs_managed_install({
    features = { maven = true },
    maven = { executable = '/custom/mvn' },
  }), false)

  -- Interrupted replacement state: target was moved to .old-* and the process
  -- stopped before moving the replacement into place. Recovery must restore the
  -- validated backup offline under the per-version lock.
  local managed_base = state.data_paths().maven
  local managed_target = vim.fs.joinpath(managed_base, '3.9.11-test')
  local managed_backup = vim.fs.joinpath(managed_base, '3.9.11-test.old-4242-9999')
  check('interrupted replacement fixture renamed target to backup', os.rename(managed_target, managed_backup), true)
  check('interrupted replacement fixture target missing', vim.fn.isdirectory(managed_target), 0)
  local recovery_transport_calls = 0
  local recovered_result, recovered_err = maven.ensure_managed({
    auto_install = false,
    features = { maven = true },
    maven = { auto_install = false },
  }, {
    version = '3.9.11-test',
    url = 'https://example.test/should-not-download.tar.gz',
    sha512 = sha512,
    transport = function()
      recovery_transport_calls = recovery_transport_calls + 1
      return nil, 'network unavailable'
    end,
  })
  check('ensure_managed recovers validated backup offline', type(recovered_result), 'table')
  check('ensure_managed backup recovery no error', recovered_err, nil)
  check('ensure_managed backup recovery did not download', recovery_transport_calls, 0)
  check(
    'ensure_managed backup recovery restores executable',
    type(recovered_result) == 'table' and vim.fn.executable(recovered_result.executable),
    1
  )
  check('ensure_managed backup recovery removes backup', vim.fn.isdirectory(managed_backup), 0)
  check('ensure_managed backup recovery restores target dir', vim.fn.isdirectory(managed_target), 1)

  -- Failed manifest save during recovery surfaces the write error and keeps a
  -- reconcilable target; a later ensure must enter the lock and reconcile it.
  local manifest_mod = require('netbeans_lsp.manifest')
  check('failed-save fixture target renamed to backup', os.rename(managed_target, managed_backup), true)
  check('failed-save fixture manifest cleared', manifest_mod.save(manifest_mod.empty()), true)
  local saved_manifest_save = manifest_mod.save
  manifest_mod.save = function()
    return nil, 'ENOSPC: no space left on device'
  end
  local fail_transport_calls = 0
  local fail_save_result, fail_save_err = maven.ensure_managed(cfg, {
    version = '3.9.11-test',
    url = 'https://example.test/apache-maven-3.9.11-test-bin.tar.gz',
    sha512 = sha512,
    transport = function()
      fail_transport_calls = fail_transport_calls + 1
      return nil, 'offline'
    end,
  })
  manifest_mod.save = saved_manifest_save
  check('manifest save failure surfaces recovery error', fail_save_result, nil)
  check(
    'manifest save failure error includes ENOSPC',
    type(fail_save_err) == 'string' and fail_save_err:find('ENOSPC', 1, true) ~= nil,
    true
  )
  check('manifest save failure did not download', fail_transport_calls, 0)
  check('manifest save failure leaves restored target for reconciliation', vim.fn.isdirectory(managed_target), 1)
  check('manifest save failure leaves current unset', manifest_mod.load().maven.current, nil)
  local retry_transport_calls = 0
  local retry_result, retry_err = maven.ensure_managed(cfg, {
    version = '3.9.11-test',
    url = 'https://example.test/apache-maven-3.9.11-test-bin.tar.gz',
    sha512 = sha512,
    transport = function()
      retry_transport_calls = retry_transport_calls + 1
      return nil, 'offline'
    end,
  })
  check('manifest recovery retry succeeds', type(retry_result), 'table')
  check('manifest recovery retry has no error', retry_err, nil)
  check('manifest recovery retry did not download', retry_transport_calls, 0)
  check('manifest recovery retry records current', manifest_mod.load().maven.current, '3.9.11-test')
  check(
    'manifest recovery retry records executable',
    manifest_mod.load().maven.installed['3.9.11-test'] and manifest_mod.load().maven.installed['3.9.11-test'].executable,
    managed_target .. '/bin/mvn'
  )

  local no_wrapper = touch_dir(vim.fs.joinpath(tmp, 'managed-maven-project'))
  write_file(vim.fs.joinpath(no_wrapper, 'pom.xml'), { '<project></project>' })
  local resolved = maven.resolve_executable(no_wrapper, { cfg = { maven = { executable = nil } } })
  check('resolve_executable falls back to managed Maven', resolved and resolved.executable, installed and installed.executable)
  check('resolve_executable managed source', resolved and resolved.source, 'managed (3.9.11-test)')

  -- Bad checksum fails and does not publish a target.
  local bad_result, bad_err = maven.ensure_managed(cfg, {
    version = '3.9.11-bad',
    url = 'https://example.test/apache-maven-3.9.11-bad-bin.tar.gz',
    sha512 = string.rep('0', 128),
    no_head = true,
    transport = function()
      error('bad cached archive should fail checksum before transport')
    end,
  })
  check('bad Maven checksum rejected', bad_result, nil)
  check('bad Maven checksum error reported', type(bad_err), 'string')
  check(
    'bad Maven checksum target not installed',
    vim.fn.isdirectory(vim.fs.joinpath(state.data_paths().maven, '3.9.11-bad')),
    0
  )
  local bad_version_result, bad_version_err = maven.ensure_managed(cfg, {
    version = '../escape',
    url = 'https://example.test/escape.tar.gz',
    sha512 = sha512,
  })
  check('invalid Maven version rejected', bad_version_result, nil)
  check('invalid Maven version error', type(bad_version_err) == 'string' and bad_version_err:find('invalid Maven version', 1, true) ~= nil, true)

  -- Direct archive installation verifies an explicit checksum before extraction.
  local bad_direct, bad_direct_err = maven.install_from_archive(archive, '3.9.11-badcheck', {
    checksum = string.rep('0', 128),
    record = false,
  })
  check('direct Maven install rejects bad checksum', bad_direct, nil)
  check('direct Maven install bad checksum error', type(bad_direct_err) == 'string', true)
  check(
    'direct Maven bad checksum target not installed',
    vim.fn.isdirectory(vim.fs.joinpath(state.data_paths().maven, '3.9.11-badcheck')),
    0
  )
  local corrupt_archive = vim.fs.joinpath(tmp, 'corrupt-maven.tar.gz')
  write_file(corrupt_archive, { 'not a tar archive' })
  local corrupt_res, corrupt_err = maven.install_from_archive(corrupt_archive, '3.9.11-corrupt', { record = false })
  check('corrupt Maven archive rejected', corrupt_res, nil)
  check('corrupt Maven archive error reported', type(corrupt_err) == 'string', true)
  check(
    'corrupt Maven archive target not installed',
    vim.fn.isdirectory(vim.fs.joinpath(state.data_paths().maven, '3.9.11-corrupt')),
    0
  )
  check(
    'corrupt Maven archive staging cleaned',
    #vim.fn.glob(vim.fs.joinpath(state.data_paths().maven, '.staging-maven-3.9.11-corrupt-*'), false, true),
    0
  )

  -- A thrown transport error releases the managed Maven lock.
  local boom_result, boom_err = maven.ensure_managed(cfg, {
    version = '3.9.11-boom',
    url = 'https://example.test/apache-maven-3.9.11-boom-bin.tar.gz',
    sha512 = sha512,
    no_head = true,
    transport = function()
      error('transport exploded')
    end,
  })
  check('thrown Maven transport error returns nil', boom_result, nil)
  check('thrown Maven transport error surfaced', type(boom_err) == 'string' and boom_err:find('transport exploded', 1, true) ~= nil, true)
  local installer = require('netbeans_lsp.installer')
  local boom_lock = installer.acquire_lock('maven-3.9.11-boom', { wait_timeout = 100 })
  check('Maven installation lock released after thrown error', type(boom_lock), 'table')
  if boom_lock then
    installer.release_lock(boom_lock)
  end

  -- resolve_invocation auto-install fallback when no mvn/wrapper exists.
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'managed-maven-auto-data')
  local original_ensure = maven.ensure_managed
  local ensured_calls = 0
  maven.ensure_managed = function(use_cfg)
    ensured_calls = ensured_calls + 1
    check('auto managed install receives cfg', use_cfg, cfg)
    return { executable = installed.executable, version = installed.version }
  end
  local auto_project = touch_dir(vim.fs.joinpath(tmp, 'managed-maven-auto-project'))
  write_file(vim.fs.joinpath(auto_project, 'pom.xml'), { '<project></project>' })
  local auto_invocation, auto_err = maven.resolve_invocation('mvn', {
    '--file=' .. vim.fs.joinpath(auto_project, 'pom.xml'),
    'validate',
  }, nil, cfg, {
    jdk_opts = {
      dirs = {},
      scan_system = false,
      toolchains = false,
      include_env = false,
    },
  })
  maven.ensure_managed = original_ensure
  check('missing Maven auto-installs managed fallback', ensured_calls, 1)
  check('auto-installed invocation succeeds', type(auto_invocation), 'table')
  check('auto-installed invocation no error', auto_err, nil)
  check('auto-installed invocation uses managed executable', auto_invocation and auto_invocation.executable, installed and installed.executable)

  vim.env.XDG_DATA_HOME = saved_data
  vim.env.PATH = saved_path
end

local function test_direct_goal_runner()
  local root = touch_dir(vim.fs.joinpath(tmp, 'maven-direct-runner'))
  write_file(vim.fs.joinpath(root, 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion><modules>',
    '  <module>app</module>',
    '</modules></project>',
  })
  write_file(vim.fs.joinpath(root, 'app', 'pom.xml'), {
    '<project><modelVersion>4.0.0</modelVersion></project>',
  })
  local java_file = vim.fs.joinpath(root, 'app', 'src', 'Main.java')
  write_file(java_file, { 'class Main {}' })
  local marker = vim.fs.joinpath(tmp, 'maven-direct-marker.txt')
  write_executable(vim.fs.joinpath(root, 'mvnw'), {
    '#!/bin/sh',
    "printf 'JAVA_HOME=%s\\nPWD=%s\\nARGS=%s\\n' \"${JAVA_HOME:-}\" \"$PWD\" \"$*\" > '" .. marker .. "'",
  })
  local jdk21 = make_fake_jdk('maven-direct-jdk21', 21, '21.0.9')
  local cfg = config.resolve({
    profile = 'full',
    jdk_home = jdk21,
    jdk = { scan_system = false, toolchains = false },
  })
  activation.set_trust(root, true)
  -- Run without maven.nvim's console module so run_goal uses its fallback.
  local saved_console = package.loaded['maven.utils.console']
  local saved_maven_config = package.loaded['maven.config']
  package.loaded['maven.utils.console'] = nil
  package.loaded['maven.config'] = nil
  maven.setup(cfg)
  local state = 'PENDING'
  local started = maven.run_goal('package', {
    path = java_file,
    silent = true,
    callback = function(result)
      state = result
    end,
  })
  check('direct goal runner starts', started, true)
  local finished = vim.wait(10000, function()
    return state ~= 'PENDING'
  end, 25)
  check('direct goal runner finishes', finished, true)
  check('direct goal runner succeeds', state, 'SUCCEED')
  local marker_text = read_text(marker) or ''
  check('direct goal runner uses aggregator wrapper', marker_text:find('PWD=' .. root, 1, true) ~= nil, true)
  check(
    'direct goal runner passes aggregator POM',
    marker_text:find('--file=' .. vim.fs.joinpath(root, 'pom.xml'), 1, true) ~= nil,
    true
  )
  check('direct goal runner passes goal', marker_text:find('package', 1, true) ~= nil, true)
  check('direct goal runner exports JDK', marker_text:find('JAVA_HOME=' .. jdk21, 1, true) ~= nil, true)
  if saved_console ~= nil then
    package.loaded['maven.utils.console'] = saved_console
  else
    package.loaded['maven.utils.console'] = nil
  end
  if saved_maven_config ~= nil then
    package.loaded['maven.config'] = saved_maven_config
  else
    package.loaded['maven.config'] = nil
  end
end

local function test_commands_install_wiring()
  local plugin = require('netbeans_lsp')
  local commands = require('netbeans_lsp.commands')
  local installer = require('netbeans_lsp.installer')
  local saved_notify = vim.notify
  local saved_plugin_config = plugin.config
  local saved_refresh = plugin.refresh
  local saved_install_missing = installer.install_missing
  local saved_needs = maven.needs_managed_install
  local saved_ensure = maven.ensure_managed
  local saved_get_clients = vim.lsp.get_clients
  local notes = {}
  vim.notify = function(msg, level)
    notes[#notes + 1] = { msg = tostring(msg), level = level }
  end
  local cfg = {
    features = { maven = true },
    maven = { auto_install = true },
  }
  plugin.config = { options = cfg, features = cfg.features }
  local refresh_calls = 0
  plugin.refresh = function()
    refresh_calls = refresh_calls + 1
    return plugin.config
  end
  installer.install_missing = function()
    return {
      netbeans = { version = '32.0.1', installed = true, launcher = '/fake/nbcode' },
      jdk = { major = 21, installed = true, home = '/fake/jdk', source = 'managed' },
    }, nil
  end
  vim.lsp.get_clients = function()
    return {}
  end
  maven.needs_managed_install = function(use_cfg)
    return use_cfg == cfg
  end
  maven.ensure_managed = function(use_cfg, opts)
    check('commands Maven ensure receives cfg', use_cfg, cfg)
    check('commands Maven ensure explicit flag', opts and opts.explicit, true)
    return { version = '3.9.11', installed = true, executable = '/fake/maven/bin/mvn' }, nil
  end
  commands.install()
  check('commands Maven install refreshes plugin', refresh_calls, 1)
  check(
    'commands Maven install reports installed Maven',
    notes[1] and notes[1].msg:find('Apache Maven 3.9.11 installed at /fake/maven/bin/mvn', 1, true) ~= nil,
    true
  )
  check('commands Maven install success level info', notes[1] and notes[1].level, vim.log.levels.INFO)
  notes = {}
  maven.ensure_managed = function()
    return nil, 'download failed'
  end
  commands.install()
  check(
    'commands Maven install reports failure',
    notes[1] and notes[1].msg:find('Apache Maven installation failed: download failed', 1, true) ~= nil,
    true
  )
  check('commands Maven install failure level error', notes[1] and notes[1].level, vim.log.levels.ERROR)

  vim.notify = saved_notify
  plugin.config = saved_plugin_config
  plugin.refresh = saved_refresh
  installer.install_missing = saved_install_missing
  maven.needs_managed_install = saved_needs
  maven.ensure_managed = saved_ensure
  vim.lsp.get_clients = saved_get_clients
end

local function test_manifest_validation()
  local manifest = require('netbeans_lsp.manifest')
  local data = manifest.empty()
  data.maven = {
    current = '../evil',
    installed = {
      ['../evil'] = { executable = '/bin/sh' },
      ['3.9.11'] = { executable = 123 },
      ['3.9.12'] = {
        executable = '/bin/mvn',
        path = 5,
        checksum = 7,
        installed_at = 'bad',
      },
    },
  }
  local saved, save_err = manifest.save(data)
  check('Maven manifest saves with validation', saved, true)
  check('Maven manifest save no error', save_err, nil)
  local loaded = manifest.load()
  check('Maven manifest drops traversal entry', loaded.maven.installed['../evil'], nil)
  check('Maven manifest drops non-string executable', loaded.maven.installed['3.9.11'], nil)
  check('Maven manifest keeps valid entry', loaded.maven.installed['3.9.12'] and loaded.maven.installed['3.9.12'].executable, '/bin/mvn')
  check('Maven manifest sanitizes path', loaded.maven.installed['3.9.12'] and loaded.maven.installed['3.9.12'].path, nil)
  check('Maven manifest sanitizes checksum', loaded.maven.installed['3.9.12'] and loaded.maven.installed['3.9.12'].checksum, nil)
  check('Maven manifest sanitizes installed_at', loaded.maven.installed['3.9.12'] and loaded.maven.installed['3.9.12'].installed_at, nil)
  check('Maven manifest drops invalid current', loaded.maven.current, nil)
  local valid = manifest.empty()
  valid.maven = {
    current = '3.9.11',
    installed = {
      ['3.9.11'] = { executable = '/opt/maven/bin/mvn', path = '/opt/maven', checksum = 'abc', installed_at = 123 },
    },
  }
  check('Maven manifest valid save', manifest.save(valid), true)
  local valid_loaded = manifest.load()
  check('Maven manifest valid current preserved', valid_loaded.maven.current, '3.9.11')
  check('Maven manifest valid path preserved', valid_loaded.maven.installed['3.9.11'].path, '/opt/maven')
  check('Maven manifest valid checksum preserved', valid_loaded.maven.installed['3.9.11'].checksum, 'abc')
  check('Maven manifest valid installed_at preserved', valid_loaded.maven.installed['3.9.11'].installed_at, 123)
end

local function test_config_validation()
  local cfg, err = config.resolve({
    profile = 'full',
    maven_jdk = '/tmp/jdk',
    maven = { executable = '/tmp/mvn', jdk_home = '/tmp/jdk', auto_install = false },
  })
  check('Maven config options resolve', err, nil)
  check('Maven config executable preserved', cfg and cfg.maven.executable, '/tmp/mvn')
  check('Maven config jdk_home preserved', cfg and cfg.maven.jdk_home, '/tmp/jdk')
  check('Maven config auto_install preserved', cfg and cfg.maven.auto_install, false)
  check('top-level maven_jdk preserved', cfg and cfg.maven_jdk, '/tmp/jdk')
  local bad_cfg, bad_err = config.resolve({ maven = { executable = 123 } })
  check('invalid maven.executable rejected', bad_cfg, nil)
  check('invalid maven.executable error', type(bad_err) == 'string' and bad_err:find('maven.executable', 1, true) ~= nil, true)
  local bad_jdk, bad_jdk_err = config.resolve({ maven_jdk = 123 })
  check('invalid maven_jdk rejected', bad_jdk, nil)
  check('invalid maven_jdk error', type(bad_jdk_err) == 'string' and bad_jdk_err:find('maven_jdk', 1, true) ~= nil, true)
  local bad_auto, bad_auto_err = config.resolve({ maven = { auto_install = 'yes' } })
  check('invalid maven.auto_install rejected', bad_auto, nil)
  check('invalid maven.auto_install error', type(bad_auto_err) == 'string' and bad_auto_err:find('maven.auto_install', 1, true) ~= nil, true)
  local bad_keymap, bad_keymap_err = config.resolve({ maven = { keymaps = { clean = 123 } } })
  check('invalid maven keymap value rejected', bad_keymap, nil)
  check(
    'invalid maven keymap error names option',
    type(bad_keymap_err) == 'string' and bad_keymap_err:find('maven.keymaps.clean', 1, true) ~= nil,
    true
  )
  local disabled_keymap = config.resolve({ maven = { keymaps = { execute = false } } })
  check('disabled maven keymap accepted', disabled_keymap and disabled_keymap.maven.keymaps.execute, false)
end

local function run()
  test_project_detection_and_nested_projects()
  test_executable_resolution()
  test_maven_jdk_resolution()
  test_invocation_launcher_and_custom_executable()
  test_console_hook_and_keymaps()
  test_trust_gates()
  test_trust_revalidation()
  test_alternate_pom_trust()
  test_maven_argument_sources()
  test_maven_config_owner_trust()
  test_symlink_trust_owners()
  test_parked_buffer_context()
  test_goal_context_and_plain_cwd()
  test_managed_maven_install()
  test_direct_goal_runner()
  test_commands_install_wiring()
  test_manifest_validation()
  test_config_validation()
end

run()

vim.notify = original_notify
vim.env.HOME = saved_env.HOME
vim.env.JAVA_HOME = saved_env.JAVA_HOME
vim.env.PATH = saved_env.PATH
vim.env.MAVEN_HOME = saved_env.MAVEN_HOME
vim.env.M2_HOME = saved_env.M2_HOME
vim.env.MAVEN_ARGS = saved_env.MAVEN_ARGS
vim.env.MAVEN_BASEDIR = saved_env.MAVEN_BASEDIR
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('MAVEN PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d Maven checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
