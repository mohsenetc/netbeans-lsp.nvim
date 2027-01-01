--- Phase 2.3 checks: automatic JDK management, detection, shared Gradle
--- resolution, managed installs/async/cancel, and setup integration.
--- Run with:
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/jdk.lua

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

local function set_java_filetype(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd('noautocmd setlocal filetype=java')
  end)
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

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local saved_env = {
  HOME = vim.env.HOME,
  JAVA_HOME = vim.env.JAVA_HOME,
  XDG_DATA_HOME = vim.env.XDG_DATA_HOME,
  XDG_CACHE_HOME = vim.env.XDG_CACHE_HOME,
  XDG_CONFIG_HOME = vim.env.XDG_CONFIG_HOME,
  PATH = vim.env.PATH,
}
vim.env.HOME = vim.fs.joinpath(tmp, 'home')
vim.fn.mkdir(vim.env.HOME, 'p')
vim.env.JAVA_HOME = nil
vim.env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'cache')

require('netbeans_lsp.progress').setup({ progress = false })
vim.notify = function() end

local platform = require('netbeans_lsp.platform')
local download = require('netbeans_lsp.download')
local manifest = require('netbeans_lsp.manifest')
local state = require('netbeans_lsp.state')
local jdk = require('netbeans_lsp.jdk')
local installer = require('netbeans_lsp.installer')
local gradle = require('netbeans_lsp.gradle')

local fake_platform = { os = 'mac', arch = 'aarch64', key = 'mac-aarch64', supported = true }

local function fake_jdk(home, version, vendor)
  write_file(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(home, 'bin', 'java'), 'rwxr-xr-x')
  write_file(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="' .. version .. '"',
    'IMPLEMENTOR="' .. (vendor or 'Temurin') .. '"',
  })
  return home
end

local function make_tar_jdk(name, root_name, mac_layout, version, vendor)
  local src = vim.fs.joinpath(tmp, 'tarsrc-' .. name)
  local home
  if mac_layout then
    home = vim.fs.joinpath(src, root_name, 'Contents', 'Home')
  else
    home = vim.fs.joinpath(src, root_name)
  end
  fake_jdk(home, version, vendor)
  write_file(vim.fs.joinpath(home, 'marker.txt'), { name })
  local dir = vim.fs.joinpath(tmp, 'jdk-archives')
  vim.fn.mkdir(dir, 'p')
  local archive = vim.fs.joinpath(dir, name .. '.tar.gz')
  local res = vim.system({ 'tar', '-czf', archive, '-C', src, root_name }, { text = true }):wait()
  local checksum = download.compute_checksum(archive, 'sha256')
  return archive, checksum, res.code
end

local function make_vsix_fixture(name)
  local src = vim.fs.joinpath(tmp, 'vsix-src-' .. name)
  local bundle = vim.fs.joinpath(src, 'extension', 'nbcode')
  write_file(vim.fs.joinpath(bundle, 'bin', 'nbcode'), { '#!/bin/sh', 'exit 0' })
  write_file(vim.fs.joinpath(bundle, 'platform', 'modules', 'org-netbeans-modules-masterfs.jar'), { 'jar' })
  write_file(vim.fs.joinpath(bundle, 'java', 'modules', 'org-netbeans-modules-java-lsp-server.jar'), { 'jar' })
  local archive = vim.fs.joinpath(tmp, 'fixtures-vsix-' .. name, 'fake.vsix')
  vim.fn.mkdir(vim.fs.dirname(archive), 'p')
  local res = vim.system({ 'zip', '-qr', archive, 'extension' }, { cwd = src, text = true }):wait()
  return archive, res.code
end

local function temurin_json(spec)
  return vim.json.encode({
    {
      vendor = 'eclipse',
      release_name = spec.version or ('jdk-' .. tostring(spec.major) .. '.0.1+1'),
      binary = {
        architecture = 'aarch64',
        os = 'mac',
        image_type = 'jdk',
        package = {
          link = spec.url,
          checksum = spec.sha256,
          name = spec.filename,
          size = spec.size or 1,
        },
      },
    },
  })
end

local fake17 = fake_jdk(vim.fs.joinpath(tmp, 'fake-jdk-17'), '17.0.12', 'Temurin')
local fake21 = fake_jdk(vim.fs.joinpath(tmp, 'fake-jdk-21'), '21.0.5', 'Temurin')
local fake25 = fake_jdk(vim.fs.joinpath(tmp, 'fake-jdk-25'), '25.0.1', 'Temurin')
local fake11 = fake_jdk(vim.fs.joinpath(tmp, 'fake-jdk-11'), '11.0.25', 'Temurin')

local project_dirs = {}

local function test_detection()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-detect')
  vim.env.JAVA_HOME = nil
  local paths = state.ensure_data_dirs()
  local managed21 = fake_jdk(vim.fs.joinpath(paths.jdks, '21'), '21.0.2', 'Temurin')
  manifest.mutate(function(d)
    d.jdks['21'] = { major = 21, home = managed21, version = '21.0.2', vendor = 'Temurin' }
  end)

  check('major version from info', jdk.major_version(jdk.info(fake17)), 17)
  check('major version from 1.8 string', jdk.major_version('1.8.0_392'), 8)
  check('major version from dotted string', jdk.major_version('21.0.13.1'), 21)

  local installed = jdk.detect_installed({
    dirs = { fake17, fake25, fake17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('detect installed dedupes dirs', #installed, 3)
  local by_home = {}
  for _, info in ipairs(installed) do
    by_home[info.home] = info
  end
  check('managed JDK source', by_home[managed21] and by_home[managed21].source, 'managed')
  check('installed JDK 17 source', by_home[fake17] and by_home[fake17].source, 'installed')
  check('installed JDK 25 major', by_home[fake25] and by_home[fake25].major, 25)

  -- Maven toolchains.xml discovery
  write_file(vim.fs.joinpath(vim.env.HOME, '.m2', 'toolchains.xml'), {
    '<toolchains><toolchain><type>jdk</type><configuration>',
    '<jdkHome>' .. fake17 .. '</jdkHome>',
    '</configuration></toolchain></toolchains>',
  })
  local with_toolchain = jdk.detect_installed({
    dirs = {},
    scan_system = false,
    include_env = false,
  })
  local toolchain_source
  for _, info in ipairs(with_toolchain) do
    if info.home == fake17 then
      toolchain_source = info.source
    end
  end
  check('toolchains.xml JDK discovered', toolchain_source, 'toolchain')
  os.remove(vim.fs.joinpath(vim.env.HOME, '.m2', 'toolchains.xml'))

  local r_managed = jdk.resolve_server({ jdk = { server_major = 21 } }, {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('server resolver picks managed JDK', r_managed.home, managed21)
  check('server resolver managed source', r_managed.source, 'managed (21)')
  check('server resolver managed major', r_managed.major, 21)

  local r_explicit_old = jdk.resolve_server({ jdk_home = fake17, jdk = { server_major = 21 } })
  check('explicit old server JDK rejected', type(r_explicit_old.error), 'string')
  check(
    'explicit old server JDK explains minimum',
    type(r_explicit_old.error) == 'string' and r_explicit_old.error:find('21', 1, true) ~= nil,
    true
  )
  local r_explicit_bad = jdk.resolve_server({ jdk_home = vim.fs.joinpath(tmp, 'missing-jdk') })
  check('invalid explicit server JDK rejected', type(r_explicit_bad.error), 'string')
  check(
    'invalid explicit server JDK names path',
    type(r_explicit_bad.error) == 'string' and r_explicit_bad.error:find('missing%-jdk') ~= nil,
    true
  )
  local r_explicit_ok = jdk.resolve_server({ jdk_home = fake21 })
  check('explicit valid server JDK accepted', r_explicit_ok.home, fake21)
  check('explicit valid server JDK source', r_explicit_ok.source, 'setup({ jdk_home = ... })')

  vim.env.JAVA_HOME = fake17
  local r_env_old = jdk.resolve_server({ jdk = { server_major = 21 } }, {
    dirs = {},
    scan_system = false,
    toolchains = false,
  })
  check('incompatible JAVA_HOME skipped for managed', r_env_old.home, managed21)
  check(
    'incompatible JAVA_HOME note recorded',
    r_env_old.notes and r_env_old.notes[1] and r_env_old.notes[1]:find('skipped', 1, true) ~= nil,
    true
  )
  vim.env.JAVA_HOME = fake21
  local r_env_ok = jdk.resolve_server({ jdk = { server_major = 21 } }, {
    dirs = {},
    scan_system = false,
    toolchains = false,
  })
  check('compatible JAVA_HOME preferred', r_env_ok.home, fake21)
  check('compatible JAVA_HOME source', r_env_ok.source, 'JAVA_HOME')
  vim.env.JAVA_HOME = nil

  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-empty')
  local r_missing = jdk.resolve_server({ jdk = { server_major = 21 } }, {
    dirs = { fake17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('missing server JDK reported', r_missing.missing, true)
  check('missing server JDK min major', r_missing.min_major, 21)
  check('missing server JDK has no error', r_missing.error, nil)
end

local function test_requirements()
  check('parse version major plain', jdk.parse_version_major('17'), 17)
  check('parse version major patch', jdk.parse_version_major('17.0.16'), 17)
  check('parse version major java 8', jdk.parse_version_major('1.8.0_392'), 8)
  check('parse version major sdkman token', jdk.parse_version_major('temurin-21.0.2+1'), 21)
  check('parse version major property rejected', jdk.parse_version_major('${java.version}'), nil)
  check('parse version major empty rejected', jdk.parse_version_major(''), nil)

  local dir = vim.fs.joinpath(tmp, 'projects')
  local function proj(name, files)
    local root = vim.fs.joinpath(dir, name)
    for path, lines in pairs(files) do
      write_file(vim.fs.joinpath(root, path), lines)
    end
    project_dirs[name] = root
    return root
  end

  proj('java-sdkman', {
    ['.java-version'] = { '17.0.16' },
    ['.sdkmanrc'] = { 'java=21.0.2-tem' },
    ['build.gradle'] = { '' },
  })
  proj('gradle-83', {
    ['settings.gradle'] = { '' },
    ['build.gradle'] = {
      'java {',
      '  toolchain {',
      '    languageVersion = JavaLanguageVersion.of(17)',
      '  }',
      '}',
    },
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
    },
  })
  proj('gradle-85-kts', {
    ['build.gradle.kts'] = {
      'kotlin { jvmToolchain(21) }',
    },
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.5-bin.zip',
    },
  })
  proj('pom-prop', {
    ['pom.xml'] = {
      '<project><properties>',
      '<java.version>21</java.version>',
      '<maven.compiler.release>${java.version}</maven.compiler.release>',
      '</properties></project>',
    },
  })
  proj('pom-plugin', {
    ['pom.xml'] = {
      '<project><build><plugins><plugin>',
      '<configuration><release>11</release></configuration>',
      '</plugin></plugins></build></project>',
    },
  })
  proj('gradle-compat', {
    ['build.gradle'] = { 'sourceCompatibility = JavaVersion.VERSION_11' },
  })
  proj('gradle-kts-version', {
    ['build.gradle.kts'] = { 'sourceCompatibility = JavaVersion.toVersion("17")' },
  })
  proj('wrapper-83-no-target', {
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
    },
  })
  proj('wrapper-85-no-target', {
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.5-bin.zip',
    },
  })
  proj('gradle-85-target17', {
    ['build.gradle'] = { 'java { toolchain { languageVersion = JavaLanguageVersion.of(17) } }' },
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.5-bin.zip',
    },
  })
  proj('gradle-83-target21-clamped', {
    ['build.gradle'] = { 'java { toolchain { languageVersion = JavaLanguageVersion.of(21) } }' },
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.3-bin.zip',
    },
  })
  proj('gradle-90-target8', {
    ['build.gradle'] = { 'sourceCompatibility = JavaVersion.VERSION_1_8' },
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0-bin.zip',
    },
  })
  proj('gradle-90-toolchain21', {
    ['build.gradle'] = { 'java { toolchain { languageVersion = JavaLanguageVersion.of(21) } }' },
    ['gradle/wrapper/gradle-wrapper.properties'] = {
      'distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0-bin.zip',
    },
  })

  local req = jdk.project_requirements(project_dirs['java-sdkman'])
  check('java-version wins target', req.target_major, 17)
  check('java-version target source', req.target_source, '.java-version')
  check('conflicting project JDK sources noted', #req.sources >= 2 and #req.notes >= 1, true)

  local req_gradle = jdk.project_requirements(project_dirs['gradle-83'])
  check('gradle toolchain target', req_gradle.target_major, 17)
  check('gradle toolchain source', req_gradle.target_source, 'build.gradle toolchain')
  check('gradle toolchain tracked separately', req_gradle.toolchain_major, 17)
  check('gradle wrapper version', req_gradle.gradle_version, '8.3')
  check('gradle 8.3 max Java', req_gradle.gradle_compat.max_java, 20)
  check('gradle 8.3 min Java', req_gradle.gradle_compat.min_java, 8)

  local req_kts = jdk.project_requirements(project_dirs['gradle-85-kts'])
  check('kotlin DSL jvmToolchain target', req_kts.target_major, 21)
  check('kotlin DSL jvmToolchain source', req_kts.target_source, 'build.gradle.kts toolchain')

  local req_v18 = jdk.project_requirements(project_dirs['gradle-90-target8'])
  check('JavaVersion.VERSION_1_8 parses as Java 8', req_v18.target_major, 8)
  check('Gradle 9.0 min Java is 17', req_v18.gradle_compat.min_java, 17)
  check('Gradle 9.0 max Java is 24', req_v18.gradle_compat.max_java, 24)

  local req_toolchain_sep = jdk.project_requirements(project_dirs['gradle-90-toolchain21'])
  check('Gradle 9.0 toolchain target 21', req_toolchain_sep.toolchain_major, 21)
  check('Gradle 9.0 toolchain compile target distinct', req_toolchain_sep.compile_major, nil)

  local req_pom = jdk.project_requirements(project_dirs['pom-prop'])
  check('maven property release target', req_pom.target_major, 21)
  check('maven property release source', req_pom.target_source, 'pom.xml (maven.compiler.release)')
  local req_plugin = jdk.project_requirements(project_dirs['pom-plugin'])
  check('maven plugin configuration release', req_plugin.target_major, 11)
  check('gradle sourceCompatibility target', jdk.project_requirements(project_dirs['gradle-compat']).target_major, 11)
  check(
    'kotlin DSL toVersion target',
    jdk.project_requirements(project_dirs['gradle-kts-version']).target_major,
    17
  )

  check('gradle 8.5 max Java', jdk.gradle_compat('8.5').max_java, 21)
  check('gradle 8.8 max Java', jdk.gradle_compat('8.8').max_java, 22)
  check('gradle 8.10 max Java', jdk.gradle_compat('8.10').max_java, 23)
  check('gradle 8.14 max Java', jdk.gradle_compat('8.14').max_java, 24)
  check('gradle 9.0 min Java', jdk.gradle_compat('9.0').min_java, 17)
  check('gradle 9.0 max Java', jdk.gradle_compat('9.0').max_java, 24)
  check('gradle 9.1 max Java', jdk.gradle_compat('9.1').max_java, 25)
  check('gradle 9.4 max Java', jdk.gradle_compat('9.4').max_java, 26)
  check('gradle 9.8 max Java', jdk.gradle_compat('9.8').max_java, 27)
  check('gradle 5.0 max Java', jdk.gradle_compat('5.0').max_java, 11)
  check('gradle 5.4 max Java', jdk.gradle_compat('5.4').max_java, 12)
  check('gradle 4.7 max Java', jdk.gradle_compat('4.7').max_java, 10)
  check('gradle 7.3 max Java', jdk.gradle_compat('7.3').max_java, 17)
  check('gradle 6.7 max Java', jdk.gradle_compat('6.7').max_java, 15)
end

local function test_resolvers()
  local base_data = vim.fs.joinpath(tmp, 'data-resolve')
  vim.env.XDG_DATA_HOME = base_data
  vim.env.JAVA_HOME = nil
  local paths = state.ensure_data_dirs()
  local managed17 = fake_jdk(vim.fs.joinpath(paths.jdks, '17'), '17.0.15', 'Temurin')
  manifest.mutate(function(d)
    d.jdks['17'] = { major = 17, home = managed17, version = '17.0.15', vendor = 'Temurin' }
  end)
  local common = {
    dirs = { fake17, fake21, fake25 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  }

  local r = jdk.resolve_gradle({}, project_dirs['gradle-83'], common)
  check('gradle 8.3 target 17 selects JDK 17', r.major, 17)
  check('gradle resolver prefers exact managed JDK', r.home, managed17)
  check('gradle resolver managed source', r.source, 'managed (17)')
  check('gradle resolver requested major', r.requested_major, 17)
  check('gradle resolver effective', r.effective, 'gradle_jdk')

  local no_man_common = {
    dirs = { fake17, fake21, fake25 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  }
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-resolve-empty')
  local r_installed = jdk.resolve_gradle({}, project_dirs['gradle-83'], no_man_common)
  check('gradle resolver selects installed JDK 17', r_installed.home, fake17)
  check('gradle resolver installed source', r_installed.source, 'installed')

  local r_kts_fallback = jdk.resolve_gradle({}, project_dirs['gradle-85-kts'], {
    dirs = { fake17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('Java 21 toolchain can use available Java 17 daemon', r_kts_fallback.home, fake17)
  check('Java 21 toolchain daemon major', r_kts_fallback.major, 17)
  check('Java 21 toolchain requested major', r_kts_fallback.requested_major, 21)
  check('Java 21 toolchain target retained', r_kts_fallback.target_major, 21)
  check(
    'Java 21 toolchain fallback noted',
    r_kts_fallback.notes
      and r_kts_fallback.notes[#r_kts_fallback.notes]:find('using compatible JDK 17', 1, true) ~= nil,
    true
  )
  local r_kts_exact = jdk.resolve_gradle({}, project_dirs['gradle-85-kts'], {
    dirs = { fake21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('target 21 selects JDK 21', r_kts_exact.home, fake21)

  local r_fallback = jdk.resolve_gradle({}, project_dirs['gradle-85-target17'], {
    dirs = { fake21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('compatible newer JDK fallback allowed', r_fallback.home, fake21)
  check('fallback major', r_fallback.major, 21)
  check(
    'fallback note recorded',
    r_fallback.notes and r_fallback.notes[#r_fallback.notes]:find('using compatible JDK 21', 1, true) ~= nil,
    true
  )

  local r_wrapper83 = jdk.resolve_gradle({}, project_dirs['wrapper-83-no-target'], {
    dirs = { fake17, fake21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('gradle 8.3 no target picks JDK 17', r_wrapper83.home, fake17)
  check('gradle 8.3 no target requested', r_wrapper83.requested_major, 17)
  local r_wrapper85 = jdk.resolve_gradle({}, project_dirs['wrapper-85-no-target'], {
    dirs = { fake21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('gradle 8.5 no target picks JDK 21', r_wrapper85.major, 21)
  local r_wrapper83_bad = jdk.resolve_gradle({}, project_dirs['wrapper-83-no-target'], {
    dirs = { fake21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('gradle 8.3 rejects incompatible JDK 21', type(r_wrapper83_bad.error), 'string')

  local r_clamped = jdk.resolve_gradle({}, project_dirs['gradle-83-target21-clamped'], {
    dirs = { fake17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('target above wrapper max clamped to JDK 17', r_clamped.home, fake17)
  check(
    'clamped target note recorded',
    r_clamped.notes and r_clamped.notes[#r_clamped.notes]:find('exceeds Gradle', 1, true) ~= nil,
    true
  )

  vim.env.JAVA_HOME = fake17
  local r_env = jdk.resolve_gradle({}, project_dirs['java-sdkman'], {
    dirs = { fake17, fake21 },
    scan_system = false,
    toolchains = false,
  })
  check('JAVA_HOME exact target selected first', r_env.home, fake17)
  check('JAVA_HOME resolver source', r_env.source, 'JAVA_HOME')
  vim.env.JAVA_HOME = nil

  check(
    'Maven-only root skipped by Gradle resolver',
    jdk.resolve_gradle({}, project_dirs['pom-prop'], {
      dirs = { fake21 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    }),
    nil
  )
  local r_pom = jdk.resolve_gradle({}, project_dirs['pom-prop'], {
    allow_non_gradle = true,
    dirs = { fake21 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('maven target resolves JDK 21', r_pom.major, 21)
  local r_pom_fallback = jdk.resolve_gradle({}, project_dirs['pom-plugin'], {
    allow_non_gradle = true,
    dirs = { fake17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('maven target 11 can fall back to newer JDK', r_pom_fallback.major, 17)
  local r_pom_11 = jdk.resolve_gradle({}, project_dirs['pom-plugin'], {
    allow_non_gradle = true,
    dirs = { fake11 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('maven target 11 selects JDK 11', r_pom_11.major, 11)

  -- Shared Gradle preparation consumes the resolver table
  local session_dir = vim.fs.joinpath(tmp, 'gradle-session')
  local userdir = vim.fs.joinpath(session_dir, 'userdir')
  vim.fn.mkdir(userdir, 'p')
  local session = {
    dir = session_dir,
    userdir = userdir,
    stderr_log = vim.fs.joinpath(session_dir, 'logs', 'stderr.log'),
    output_log = vim.fs.joinpath(session_dir, 'logs', 'output.log'),
    messages_log = vim.fs.joinpath(userdir, 'var', 'log', 'messages.log'),
  }
  local shared = gradle.prepare(session, project_dirs['gradle-83'], function(root)
    return jdk.resolve_gradle({}, root, {
      dirs = { fake17 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    })
  end)
  check('gradle.prepare accepts resolver table', shared.error, nil)
  check('gradle.prepare uses shared JDK', shared.jdk_home, fake17)
  check('gradle.prepare effective gradle_jdk', shared.effective, 'gradle_jdk')
  check(
    'gradle.prepare writes platform for shared JDK',
    vim.fn.filereadable(userdir .. '/config/Services/Platforms/org-netbeans-api-java-Platform/netbeans_lsp_jdk_17.xml'),
    1
  )
  local session_err_dir = vim.fs.joinpath(tmp, 'gradle-session-err')
  local err_userdir = vim.fs.joinpath(session_err_dir, 'userdir')
  vim.fn.mkdir(err_userdir, 'p')
  local failed_prepare = gradle.prepare({
    dir = session_err_dir,
    userdir = err_userdir,
    stderr_log = vim.fs.joinpath(session_err_dir, 'logs', 'stderr.log'),
    output_log = vim.fs.joinpath(session_err_dir, 'logs', 'output.log'),
    messages_log = vim.fs.joinpath(err_userdir, 'var', 'log', 'messages.log'),
  }, project_dirs['wrapper-83-no-target'], function(root)
    return jdk.resolve_gradle({}, root, {
      dirs = { fake21 },
      scan_system = false,
      toolchains = false,
      include_env = false,
    })
  end)
  check('gradle.prepare propagates resolver error', type(failed_prepare.error), 'string')
  check(
    'gradle.prepare error mentions no compatible JDK',
    type(failed_prepare.error) == 'string' and failed_prepare.error:find('no compatible JDK', 1, true) ~= nil,
    true
  )

  -- Automatic managed JDK download from cached archive during Gradle resolution
  local archive17, checksum17 = make_tar_jdk('jdk17-fixture', 'jdk-17.0.16+8', true, '17.0.16', 'Temurin')
  local auto_data = vim.fs.joinpath(tmp, 'data-gradle-auto')
  vim.env.XDG_DATA_HOME = auto_data
  local downloads = state.ensure_data_dirs().downloads
  local cached = vim.fs.joinpath(downloads, 'jdk17-fixture.tar.gz')
  local fd = io.open(cached, 'wb')
  fd:write(io.open(archive17, 'rb'):read('*a'))
  fd:close()
  local spec = {
    major = 17,
    url = 'https://example.test/jdk17-fixture.tar.gz',
    filename = 'jdk17-fixture.tar.gz',
    sha256 = checksum17,
  }
  local auto_cfg = { auto_install = true, jdk = { auto_install = true, server_major = 21 } }
  local r_auto = jdk.resolve_gradle(auto_cfg, project_dirs['gradle-83'], {
    ensure = true,
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
    platform = fake_platform,
    no_head = true,
    http_text = function()
      return temurin_json(spec)
    end,
    transport = function()
      return nil, 'cached archive should be reused'
    end,
  })
  check('gradle resolver auto-installs missing JDK 17', r_auto.error, nil)
  check('gradle resolver auto-installed major', r_auto.major, 17)
  check(
    'gradle resolver auto-installed home',
    r_auto.home,
    vim.fs.joinpath(auto_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '17')
  )
  check('gradle resolver marks installed', r_auto.installed, true)
  check('gradle resolver records managed source', r_auto.source, 'managed (17)')
  check('gradle resolver manifest records JDK', manifest.load().jdks['17'] ~= nil, true)

  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-g90-manual')
  state.ensure_data_dirs()
  local r_g90_none = jdk.resolve_gradle({}, project_dirs['gradle-90-target8'], {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('Gradle 9 target 8 requests runtime inside interval', r_g90_none.requested_major, 17)
  check('Gradle 9 target 8 with no JDK errors', type(r_g90_none.error), 'string')
  local r_g90 = jdk.resolve_gradle({}, project_dirs['gradle-90-target8'], {
    dirs = { fake17 },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('Gradle 9 target 8 selects compatible daemon 17', r_g90.home, fake17)
  check('Gradle 9 target 8 daemon major is 17', r_g90.major, 17)
  check('Gradle 9 target 8 compile target retained', r_g90.target_major, 8)

  local g90_auto_data = vim.fs.joinpath(tmp, 'data-g90-auto')
  vim.env.XDG_DATA_HOME = g90_auto_data
  local g90_downloads = state.ensure_data_dirs().downloads
  local g90_cached = vim.fs.joinpath(g90_downloads, 'jdk17-fixture.tar.gz')
  local g90_fd = io.open(g90_cached, 'wb')
  g90_fd:write(io.open(archive17, 'rb'):read('*a'))
  g90_fd:close()
  local r_g90_auto = jdk.resolve_gradle(auto_cfg, project_dirs['gradle-90-target8'], {
    ensure = true,
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
    platform = fake_platform,
    no_head = true,
    http_text = function()
      return temurin_json(spec)
    end,
    transport = function()
      return nil, 'cached archive should be reused'
    end,
  })
  check('Gradle 9 target 8 auto-install constrained', r_g90_auto.error, nil)
  check('Gradle 9 target 8 auto-install major 17', r_g90_auto.major, 17)
  check(
    'Gradle 9 target 8 auto-install path',
    r_g90_auto.home,
    vim.fs.joinpath(g90_auto_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '17')
  )
  check(
    'Gradle 9 target 8 did not install Java 8',
    vim.fn.isdirectory(vim.fs.joinpath(g90_auto_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '8')),
    0
  )

  local noauto_data = vim.fs.joinpath(tmp, 'data-gradle-noauto')
  vim.env.XDG_DATA_HOME = noauto_data
  state.ensure_data_dirs()
  local r_noauto = jdk.resolve_gradle(
    { auto_install = false, jdk = { auto_install = false, server_major = 21 } },
    project_dirs['gradle-83'],
    {
      ensure = true,
      dirs = {},
      scan_system = false,
      toolchains = false,
      include_env = false,
    }
  )
  check('gradle resolver without auto-install errors', type(r_noauto.error), 'string')
  check(
    'auto-install disabled leaves no JDK install',
    vim.fn.isdirectory(vim.fs.joinpath(noauto_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '17')),
    0
  )

  -- Explicit server JDK is offered as a Gradle runtime candidate when in range
  local server_cand_data = vim.fs.joinpath(tmp, 'data-server-candidate')
  vim.env.XDG_DATA_HOME = server_cand_data
  state.ensure_data_dirs()
  local server_cfg = {
    jdk_home = fake21,
    jdk = { server_major = 21, scan_system = false, toolchains = false },
  }
  local r_server_85 = jdk.resolve_gradle(server_cfg, project_dirs['wrapper-85-no-target'], {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('explicit server JDK candidate selected for Gradle 8.5', r_server_85.error, nil)
  check('explicit server JDK candidate home', r_server_85.home, fake21)
  check('explicit server JDK candidate major', r_server_85.major, 21)
  check('explicit server JDK candidate source', r_server_85.source, 'server')
  local r_server_83 = jdk.resolve_gradle(server_cfg, project_dirs['wrapper-83-no-target'], {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('server JDK outside wrapper interval rejected', type(r_server_83.error), 'string')
  check(
    'server JDK rejection did not download',
    vim.fn.isdirectory(vim.fs.joinpath(server_cand_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '17')),
    0
  )
  local r_server_85_fallback = jdk.resolve_gradle(
    server_cfg,
    project_dirs['gradle-85-target17'],
    {
      dirs = {},
      scan_system = false,
      toolchains = false,
      include_env = false,
    }
  )
  check('server JDK used as compatible fallback', r_server_85_fallback.home, fake21)
  check('server JDK fallback major', r_server_85_fallback.major, 21)
end

local function test_managed_jdk_install()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-jdk-install')
  vim.env.JAVA_HOME = nil
  local archive17a, sha17a = make_tar_jdk('jdk17-a', 'jdk-17.0.12+7', true, '17.0.12', 'Temurin')
  local archive17b, sha17b = make_tar_jdk('jdk17-b', 'jdk-17.0.13+8', false, '17.0.13', 'Temurin')
  local archive21, sha21 = make_tar_jdk('jdk21-fixture', 'jdk-21.0.2+1', false, '21.0.2', 'Temurin')
  check('JDK tarball fixture checksums', type(sha17a) == 'string' and #sha17a, 64)

  local installed = installer.install_jdk_from_archive(archive17a, 17, { checksum = sha17a })
  local paths = state.data_paths()
  local jdk17_home = vim.fs.joinpath(paths.jdks, '17')
  check('install JDK 17 returns home', installed and installed.home, jdk17_home)
  check('install JDK 17 info major', installed and installed.info and installed.major, 17)
  check('install JDK 17 version', installed and installed.version, '17.0.12')
  check('installed JDK java executable', vim.fn.executable(vim.fs.joinpath(jdk17_home, 'bin', 'java')), 1)
  check('installed JDK manifest entry', manifest.load().jdks['17'] and manifest.load().jdks['17'].home, jdk17_home)
  check('installed JDK marker a', table.concat(vim.fn.readfile(vim.fs.joinpath(jdk17_home, 'marker.txt')), ''), 'jdk17-a')

  local reused = installer.install_jdk_from_archive(archive17a, 17, { checksum = sha17a })
  check('existing JDK archive install reused', reused and reused.cached, true)
  check('existing JDK archive install not reinstalled', reused and reused.installed, false)

  -- Manifest write failure restores previous JDK directory
  manifest._fs = {
    fs_open = vim.uv.fs_open,
    fs_write = function()
      return nil, 'ENOSPC'
    end,
    fs_fsync = vim.uv.fs_fsync,
    fs_close = vim.uv.fs_close,
    fs_rename = vim.uv.fs_rename,
  }
  local failed, failed_err = installer.install_jdk_from_archive(archive17b, 17, {
    force = true,
    checksum = sha17b,
  })
  manifest._fs = nil
  check('JDK manifest failure returns error', failed, nil)
  check(
    'JDK manifest failure reports write error',
    type(failed_err) == 'string' and failed_err:find('write', 1, true) ~= nil,
    true
  )
  check(
    'JDK manifest failure restores old marker',
    table.concat(vim.fn.readfile(vim.fs.joinpath(jdk17_home, 'marker.txt')), ''),
    'jdk17-a'
  )
  check(
    'JDK manifest failure leaves no backup',
    #vim.fn.globpath(paths.jdks, '*.old-*', false, true),
    0
  )

  local installed_b = installer.install_jdk_from_archive(archive17b, 17, {
    force = true,
    checksum = sha17b,
  })
  check('JDK force update succeeds', installed_b and installed_b.version, '17.0.13')
  check(
    'JDK update marker b',
    table.concat(vim.fn.readfile(vim.fs.joinpath(jdk17_home, 'marker.txt')), ''),
    'jdk17-b'
  )

  -- Crash while target was moved aside: recover backup offline
  local backup_path = jdk17_home .. '.old-crash'
  vim.uv.fs_rename(jdk17_home, backup_path)
  local recovered = installer.ensure_jdk({}, {
    major = 17,
    http_text = function()
      return nil, 'must not fetch metadata when recovering backup'
    end,
  })
  check('ensure_jdk recovers JDK backup', recovered and recovered.home, jdk17_home)
  check(
    'recovered JDK content intact',
    table.concat(vim.fn.readfile(vim.fs.joinpath(jdk17_home, 'marker.txt')), ''),
    'jdk17-b'
  )
  check('recovered JDK backup removed', vim.fn.isdirectory(backup_path), 0)
  check('recovered JDK manifest valid', manifest.load().jdks['17'] ~= nil, true)

  local ensured_existing = installer.ensure_jdk({}, {
    major = 17,
    http_text = function()
      return nil, 'must not fetch metadata for installed JDK'
    end,
  })
  check('ensure_jdk reuses installed JDK', ensured_existing and ensured_existing.cached, true)
  check('ensure_jdk installed path', ensured_existing and ensured_existing.home, jdk17_home)

  local invalid, invalid_err = installer.ensure_jdk({}, { major = '../escape' })
  check('ensure_jdk rejects invalid major', invalid, nil)
  check(
    'ensure_jdk invalid major explains',
    type(invalid_err) == 'string' and invalid_err:find('invalid', 1, true) ~= nil,
    true
  )

  -- Automatic Temurin metadata + cached archive install for major 21
  local cached21 = vim.fs.joinpath(paths.downloads, 'jdk21-fixture.tar.gz')
  local fd21 = io.open(cached21, 'wb')
  fd21:write(io.open(archive21, 'rb'):read('*a'))
  fd21:close()
  local spec21 = {
    major = 21,
    url = 'https://example.test/jdk21-fixture.tar.gz',
    filename = 'jdk21-fixture.tar.gz',
    sha256 = sha21,
  }
  local installed21 = installer.ensure_jdk({}, {
    major = 21,
    platform = fake_platform,
    no_head = true,
    http_text = function()
      return temurin_json(spec21)
    end,
    transport = function()
      return nil, 'cached archive should be reused'
    end,
  })
  local jdk21_home = vim.fs.joinpath(paths.jdks, '21')
  check('ensure_jdk auto installs Temurin 21', installed21 and installed21.home, jdk21_home)
  check('ensure_jdk 21 cached archive flag', installed21 and installed21.cached, true)
  check('ensure_jdk 21 version', installed21 and installed21.version, '21.0.2')
  check('ensure_jdk 21 manifest entry', manifest.load().jdks['21'] and manifest.load().jdks['21'].home, jdk21_home)

  local resolved_server = installer.ensure_server_jdk({ jdk = { server_major = 21 } }, {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('ensure_server_jdk uses managed JDK', resolved_server and resolved_server.home, jdk21_home)
  check('ensure_server_jdk source managed', resolved_server and resolved_server.source, 'managed (21)')

  -- Async JDK install from cached archive
  local async_data = vim.fs.joinpath(tmp, 'data-jdk-async')
  vim.env.XDG_DATA_HOME = async_data
  local async_paths = state.ensure_data_dirs()
  local async_cached = vim.fs.joinpath(async_paths.downloads, 'jdk21-fixture.tar.gz')
  local afd = io.open(async_cached, 'wb')
  afd:write(io.open(archive21, 'rb'):read('*a'))
  afd:close()
  vim.env.XDG_DATA_HOME = async_data
  local async_done = false
  local async_result
  local async_err
  installer.ensure_jdk_async({}, {
    major = 21,
    platform = fake_platform,
    no_head = true,
    async_http_text = function(_, _, cb)
      cb(temurin_json(spec21))
    end,
  }, function(result, err)
    async_done = true
    async_result = result
    async_err = err
  end)
  local async_finished = vim.wait(6000, function()
    return async_done
  end, 20)
  check('async JDK install completes', async_finished, true)
  check('async JDK install has no error', async_err, nil)
  check(
    'async JDK install home',
    async_result and async_result.home,
    vim.fs.joinpath(async_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '21')
  )
  check(
    'async JDK install java executable',
    vim.fn.executable(vim.fs.joinpath(async_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '21', 'bin', 'java')),
    1
  )

  -- Async JDK cancellation preserves partial and releases lock
  local cancel_data = vim.fs.joinpath(tmp, 'data-jdk-cancel')
  vim.env.XDG_DATA_HOME = cancel_data
  state.ensure_data_dirs()
  local cancel_started = false
  local cancel_done = false
  local cancel_result
  local cancel_err
  local cancel_part_path
  installer.ensure_jdk_async({}, {
    major = 21,
    platform = fake_platform,
    no_head = true,
    async_http_text = function(_, _, cb)
      cb(temurin_json(spec21))
    end,
    async_transport = function(_, part_path, _, cb)
      cancel_started = true
      cancel_part_path = part_path
      local fd = io.open(part_path, 'wb')
      fd:write(string.rep('x', 100))
      fd:close()
      return {
        kill = function()
          cb(nil, 'download cancelled')
        end,
      }
    end,
  }, function(result, err)
    cancel_done = true
    cancel_result = result
    cancel_err = err
  end)
  local cancel_started_ok = vim.wait(3000, function()
    return cancel_started
  end, 20)
  check('async JDK cancel starts transport', cancel_started_ok, true)
  installer.cancel()
  local cancel_finished = vim.wait(3000, function()
    return cancel_done
  end, 20)
  check('async JDK cancel completes', cancel_finished, true)
  check('async JDK cancel returns no result', cancel_result, nil)
  check(
    'async JDK cancel error mentions cancel',
    type(cancel_err) == 'string' and cancel_err:find('cancel', 1, true) ~= nil,
    true
  )
  check(
    'async JDK cancel preserves partial',
    cancel_part_path ~= nil and vim.fn.filereadable(cancel_part_path) == 1,
    true
  )
  check('async JDK cancel clears state', installer.is_installing(), false)
  local lock_probe, lock_probe_err = installer.acquire_lock('jdk-21', { wait_timeout = 200 })
  check('async JDK cancel releases lock', lock_probe_err, nil)
  if lock_probe then
    installer.release_lock(lock_probe)
  end
  if cancel_part_path then
    os.remove(cancel_part_path)
  end

  -- Async JDK filesystem error releases lock and completes
  local err_data = vim.fs.joinpath(tmp, 'data-jdk-fs-error')
  vim.env.XDG_DATA_HOME = err_data
  local err_root = vim.fs.joinpath(err_data, 'nvim', 'netbeans-lsp.nvim')
  vim.fn.mkdir(err_root, 'p')
  write_file(vim.fs.joinpath(err_root, 'jdks'), { 'not a directory' })
  local fs_done = false
  local fs_result
  local fs_err
  installer.ensure_jdk_async({}, { major = 21 }, function(result, err)
    fs_done = true
    fs_result = result
    fs_err = err
  end)
  local fs_finished = vim.wait(3000, function()
    return fs_done
  end, 20)
  check('async JDK fs error completes', fs_finished, true)
  check('async JDK fs error returns nil', fs_result, nil)
  check('async JDK fs error message', type(fs_err) == 'string' and #fs_err > 0, true)
  check('async JDK fs error clears installing', installer.is_installing(), false)
  local fs_lock, fs_lock_err = installer.acquire_lock('jdk-21', { wait_timeout = 200 })
  check('async JDK fs error releases lock', fs_lock_err, nil)
  if fs_lock then
    installer.release_lock(fs_lock)
  end
end

local function test_setup_integration()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-setup-jdk')
  vim.env.JAVA_HOME = nil
  vim.env.PATH = (vim.fs.dirname(vim.v.progpath) or '/usr/bin') .. ':/usr/bin:/bin:/usr/sbin:/sbin'
  local archive_vsix, zip_code = make_vsix_fixture('setup-nb')
  check('setup fixture NetBeans VSIX created', zip_code, 0)
  local nb = installer.install_from_archive(archive_vsix, '32.0.1', {})
  check('setup fixture NetBeans installed', nb ~= nil, true)

  local archive21, sha21 = make_tar_jdk('jdk-setup-21', 'jdk-21.0.2+1', true, '21.0.2', 'Temurin')
  local paths = state.ensure_data_dirs()
  local cached = vim.fs.joinpath(paths.downloads, 'jdk-setup-21.tar.gz')
  local fd = io.open(cached, 'wb')
  fd:write(io.open(archive21, 'rb'):read('*a'))
  fd:close()
  local spec = {
    major = 21,
    url = 'https://example.test/jdk-setup-21.tar.gz',
    filename = 'jdk-setup-21.tar.gz',
    sha256 = sha21,
    version = 'jdk-21.0.2+1',
  }
  local plugin = require('netbeans_lsp')
  local original_lookup_async = jdk.lookup_temurin_async
  jdk.lookup_temurin_async = function(major, _, cb)
    if tonumber(major) == 21 then
      cb(spec)
    else
      cb(nil, 'unexpected major ' .. tostring(major))
    end
  end
  plugin.setup({
    activation = { trust = false },
    profile = 'core',
    progress = false,
    netbeans = { version = '32.0.1' },
    jdk = { scan_system = false },
  })
  check('setup queues background server JDK install', plugin.config.setup_pending, true)
  local setup_done = vim.wait(7000, function()
    return plugin.config ~= nil and not plugin.config.setup_pending
  end, 20)
  jdk.lookup_temurin_async = original_lookup_async
  check('setup with JDK auto-install settles', setup_done, true)
  check('setup with JDK auto-install has no error', plugin.config and plugin.config.setup_error, nil)
  check('setup uses managed NetBeans launcher', plugin.config and plugin.config.launcher_managed, true)
  check(
    'setup resolved managed server JDK home',
    plugin.config and plugin.config.jdk_home,
    vim.fs.joinpath(vim.env.XDG_DATA_HOME, 'nvim', 'netbeans-lsp.nvim', 'jdks', '21')
  )
  check('setup resolved managed JDK source', plugin.config and plugin.config.jdk_source, 'managed (21)')
  check('setup records JDK major', plugin.config and plugin.config.jdk_major, 21)
  check('setup removes jdk_missing flag', plugin.config and plugin.config.jdk_missing, nil)
  check('setup manifest records JDK 21', manifest.load().jdks['21'] ~= nil, true)

  local test_launcher = vim.fn.exepath('/bin/sh')
  if test_launcher == '' then
    test_launcher = '/bin/sh'
  end
  plugin.setup({
    activation = { trust = false },
    profile = 'core',
    launcher = test_launcher,
    jdk_home = vim.fs.joinpath(tmp, 'does-not-exist-jdk'),
    progress = false,
  })
  check('setup rejects invalid explicit jdk_home', type(plugin.config.setup_error), 'string')
  check(
    'setup invalid jdk_home explains',
    type(plugin.config.setup_error) == 'string' and plugin.config.setup_error:find('jdk_home', 1, true) ~= nil,
    true
  )

  plugin.setup({
    activation = { trust = false },
    profile = 'core',
    launcher = test_launcher,
    jdk = { scan_system = false },
    progress = false,
  })
  check('setup reuses managed JDK for server', plugin.config.setup_error, nil)
  check(
    'setup managed JDK home',
    plugin.config.jdk_home,
    vim.fs.joinpath(vim.env.XDG_DATA_HOME, 'nvim', 'netbeans-lsp.nvim', 'jdks', '21')
  )
  check('setup managed JDK source', plugin.config.jdk_source, 'managed (21)')

  -- Setup with no compatible JDK and non-bundle custom launcher skips download
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-no-jdk')
  state.ensure_data_dirs()
  plugin.setup({
    activation = { trust = false },
    profile = 'core',
    launcher = test_launcher,
    jdk = { auto_install = false, scan_system = false },
    progress = false,
  })
  check('setup without JDK and auto-install disabled succeeds', plugin.config.setup_error, nil)
  check('setup marks JDK missing', plugin.config.jdk_missing, true)
  check('setup leaves JDK home unset', plugin.config.jdk_home, nil)
end

local function test_validation_safety()
  vim.env.XDG_DATA_HOME = vim.fs.joinpath(tmp, 'data-validation')
  vim.env.JAVA_HOME = nil
  state.ensure_data_dirs()

  local nonexec = vim.fs.joinpath(tmp, 'jdk-nonexec')
  write_file(vim.fs.joinpath(nonexec, 'release'), { 'JAVA_VERSION="21.0.2"', 'IMPLEMENTOR="Temurin"' })
  write_file(vim.fs.joinpath(nonexec, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  vim.fn.setfperm(vim.fs.joinpath(nonexec, 'bin', 'java'), 'rw-r--r--')
  check('nonexecutable java is not executable', vim.fn.executable(vim.fs.joinpath(nonexec, 'bin', 'java')), 0)
  local nonexec_home, nonexec_err = jdk.resolve_home(nonexec)
  check('nonexecutable JDK rejected', nonexec_home, nil)
  check(
    'nonexecutable JDK error mentions bin/java',
    type(nonexec_err) == 'string' and nonexec_err:find('bin/java', 1, true) ~= nil,
    true
  )
  local nonexec_server = jdk.resolve_server({ jdk_home = nonexec })
  check('nonexecutable explicit server JDK rejected', type(nonexec_server.error), 'string')
  local nonexec_detected = jdk.detect_installed({
    dirs = { nonexec },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('nonexecutable JDK excluded from detection', #nonexec_detected, 0)

  local unknown = vim.fs.joinpath(tmp, 'jdk-unknown')
  write_file(vim.fs.joinpath(unknown, 'bin', 'java'), {
    '#!/bin/sh',
    'echo "no version here" >&2',
    'exit 1',
  })
  vim.fn.setfperm(vim.fs.joinpath(unknown, 'bin', 'java'), 'rwxr-xr-x')
  local unknown_info = jdk.info(unknown)
  check('unknown JDK version is nil', unknown_info.version, nil)
  check('unknown JDK spec version is nil', unknown_info.spec_version, nil)
  check('unknown JDK major is nil', unknown_info.major, nil)
  local unknown_server = jdk.resolve_server({ jdk_home = unknown })
  check('unknown explicit server JDK rejected', type(unknown_server.error), 'string')
  check(
    'unknown explicit server JDK error mentions version',
    type(unknown_server.error) == 'string' and unknown_server.error:find('determine Java version', 1, true) ~= nil,
    true
  )
  local unknown_detected = jdk.detect_installed({
    dirs = { unknown },
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check('unknown-version JDK excluded from detection', #unknown_detected, 0)

  vim.env.JAVA_HOME = unknown
  local unknown_env = jdk.resolve_server({ jdk = { server_major = 21 } }, {
    dirs = {},
    scan_system = false,
    toolchains = false,
  })
  check('unknown JAVA_HOME falls through as missing', unknown_env.missing, true)
  check(
    'unknown JAVA_HOME note recorded',
    unknown_env.notes and unknown_env.notes[1] and unknown_env.notes[1]:find('could not determine', 1, true) ~= nil,
    true
  )
  vim.env.JAVA_HOME = nil

  local slow = vim.fs.joinpath(tmp, 'jdk-slow')
  write_file(vim.fs.joinpath(slow, 'bin', 'java'), {
    '#!/bin/sh',
    'while :; do :; done',
  })
  vim.fn.setfperm(vim.fs.joinpath(slow, 'bin', 'java'), 'rwxr-xr-x')
  local probe_started = vim.uv.now()
  local slow_info = jdk.info(slow)
  local probe_elapsed = vim.uv.now() - probe_started
  check('slow version probe returns no version', slow_info.version, nil)
  check('slow version probe is bounded', probe_elapsed < 5000, true)

  local bad_src = vim.fs.joinpath(tmp, 'bad-jdk-src')
  local bad_home = vim.fs.joinpath(bad_src, 'jdk-21-broken')
  write_file(vim.fs.joinpath(bad_home, 'bin', 'java'), {
    '#!/bin/sh',
    'echo "no version" >&2',
    'exit 1',
  })
  vim.fn.setfperm(vim.fs.joinpath(bad_home, 'bin', 'java'), 'rwxr-xr-x')
  local bad_archive = vim.fs.joinpath(tmp, 'bad-jdk.tar.gz')
  local ok_tar = vim.system({ 'tar', '-czf', bad_archive, '-C', bad_src, 'jdk-21-broken' }, { text = true }):wait()
  check('bad JDK archive fixture created', ok_tar.code, 0)
  local bad_sha = download.compute_checksum(bad_archive, 'sha256')
  local bad_installed, bad_install_err = installer.install_jdk_from_archive(bad_archive, 21, {
    checksum = bad_sha,
  })
  check('managed JDK archive with unknown version rejected', bad_installed, nil)
  check(
    'unknown-version JDK archive error explains',
    type(bad_install_err) == 'string' and bad_install_err:find('not Java 21', 1, true) ~= nil,
    true
  )
  check(
    'unknown-version JDK archive leaves no target',
    vim.fn.isdirectory(vim.fs.joinpath(state.data_paths().jdks, '21')),
    0
  )
  check(
    'unknown-version JDK archive cleanup leaves no staging',
    #vim.fn.globpath(state.data_paths().jdks, '.staging-*', false, true),
    0
  )
end

local function test_gradle_gating_and_background()
  local plugin = require('netbeans_lsp')
  local config = require('netbeans_lsp.config')
  local archive17, sha17 = make_tar_jdk('jdk-bg-fixture', 'jdk-17.0.16+8', true, '17.0.16', 'Temurin')
  local saved_lookup_async = jdk.lookup_temurin_async

  local maven_data = vim.fs.joinpath(tmp, 'data-gradle-maven-gate')
  vim.env.XDG_DATA_HOME = maven_data
  state.ensure_data_dirs()
  local lookup_called = false
  jdk.lookup_temurin_async = function(major, _, cb)
    lookup_called = true
    cb({
      url = 'https://example.test/unexpected.tar.gz',
      filename = 'unexpected.tar.gz',
      sha256 = sha17,
      major = major,
    })
  end
  local cfg = config.resolve({
    profile = 'core',
    auto_install = true,
    jdk = { scan_system = false, toolchains = false, auto_install = true },
  })
  local resolver = plugin._gradle_jdk_resolver(cfg)
  local maven_res = resolver(project_dirs['pom-prop'])
  check('init Gradle resolver skips Maven-only root', maven_res, nil)
  vim.wait(150)
  check('Maven-only root does not request Gradle JDK lookup', lookup_called, false)
  check(
    'Maven-only root creates no managed JDK directory',
    vim.fn.isdirectory(vim.fs.joinpath(maven_data, 'nvim', 'netbeans-lsp.nvim', 'jdks', '17')),
    0
  )

  local bg_data = vim.fs.joinpath(tmp, 'data-gradle-background')
  vim.env.XDG_DATA_HOME = bg_data
  state.ensure_data_dirs()
  cfg = config.resolve({
    profile = 'core',
    auto_install = true,
    jdk = { scan_system = false, toolchains = false, auto_install = true },
  })
  resolver = plugin._gradle_jdk_resolver(cfg)
  check(
    'Gradle root needs deferred JDK provisioning',
    plugin._gradle_jdk_needed_major(cfg, project_dirs['gradle-83']),
    17
  )
  check(
    'Maven root needs no Gradle JDK provisioning',
    plugin._gradle_jdk_needed_major(cfg, project_dirs['pom-prop']),
    nil
  )
  local started = vim.uv.now()
  local missing_res = resolver(project_dirs['gradle-83'])
  local elapsed = vim.uv.now() - started
  check('Gradle resolver reports missing JDK without blocking', type(missing_res.error), 'string')
  check('Gradle resolver requested major is 17', missing_res.requested_major, 17)
  check('Gradle resolver spawn path is fast', elapsed < 1000, true)
  vim.wait(150)
  check('pure resolver does not trigger downloads', lookup_called, false)
  jdk.lookup_temurin_async = saved_lookup_async

  local explicit_session_dir = vim.fs.joinpath(tmp, 'explicit-gradle-session')
  local explicit_userdir = vim.fs.joinpath(explicit_session_dir, 'userdir')
  vim.fn.mkdir(explicit_userdir, 'p')
  local explicit = gradle.prepare({
    dir = explicit_session_dir,
    userdir = explicit_userdir,
    stderr_log = vim.fs.joinpath(explicit_session_dir, 'logs', 'stderr.log'),
    output_log = vim.fs.joinpath(explicit_session_dir, 'logs', 'output.log'),
    messages_log = vim.fs.joinpath(explicit_userdir, 'var', 'log', 'messages.log'),
  }, project_dirs['gradle-83'], fake17)
  check('explicit gradle_jdk still works', explicit.error, nil)
  check('explicit gradle_jdk selected', explicit.jdk_home, fake17)
  check('explicit gradle_jdk effective', explicit.effective, 'gradle_jdk')
end

local function test_manifest_concurrency_and_staging_isolation()
  local test_file = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p'))
  local repo_root = vim.fs.dirname(vim.fs.dirname(test_file))
  local archive17, sha17 = make_tar_jdk('jdk17-concurrent', 'jdk-17.0.12+7', true, '17.0.12', 'Temurin')
  local archive21, sha21 = make_tar_jdk('jdk21-concurrent', 'jdk-21.0.2+1', false, '21.0.2', 'Temurin')
  local archive_nb, zip_code = make_vsix_fixture('nb-concurrent')
  check('concurrent NetBeans fixture created', zip_code, 0)
  local sha_nb = download.compute_checksum(archive_nb, 'sha512')

  local data_concurrent = vim.fs.joinpath(tmp, 'data-concurrent')
  vim.env.XDG_DATA_HOME = data_concurrent
  local paths = state.ensure_data_dirs()
  local function copy_into_downloads(source, filename)
    local dest = vim.fs.joinpath(paths.downloads, filename)
    local fd = io.open(dest, 'wb')
    fd:write(io.open(source, 'rb'):read('*a'))
    fd:close()
  end
  copy_into_downloads(archive17, 'jdk17-concurrent.tar.gz')
  copy_into_downloads(archive21, 'jdk21-concurrent.tar.gz')
  copy_into_downloads(archive_nb, 'netbeans-concurrent.vsix')

  local meta17 = temurin_json({
    major = 17,
    url = 'https://example.test/jdk17-concurrent.tar.gz',
    filename = 'jdk17-concurrent.tar.gz',
    sha256 = sha17,
  })
  local meta21 = temurin_json({
    major = 21,
    url = 'https://example.test/jdk21-concurrent.tar.gz',
    filename = 'jdk21-concurrent.tar.gz',
    sha256 = sha21,
  })
  local worker = vim.fs.joinpath(tmp, 'concurrent_worker.lua')
  write_file(worker, {
    "local installer = require('netbeans_lsp.installer')",
    "local kind = os.getenv('NB_CONC_KIND')",
    'local res, err',
    "if kind == 'jdk' then",
    "  res, err = installer.ensure_jdk({}, {",
    "    major = tonumber(os.getenv('NB_CONC_MAJOR')),",
    "    platform = { os = 'mac', arch = 'aarch64', key = 'mac-aarch64', supported = true },",
    '    no_head = true,',
    "    http_text = function() return os.getenv('NB_CONC_METADATA') end,",
    "    transport = function() return nil, 'cached archive should be reused' end,",
    '  })',
    "elseif kind == 'netbeans' then",
    '  res, err = installer.ensure_netbeans({',
    "    netbeans = { version = '32.0.1', url = os.getenv('NB_CONC_NB_URL'), sha512 = os.getenv('NB_CONC_NB_SHA') },",
    "  }, { no_head = true, transport = function() return nil, 'cached archive should be reused' end })",
    'end',
    'if res then',
    "  vim.fn.writefile({ 'OK' }, os.getenv('NB_CONC_RESULT'))",
    "  vim.cmd('qa!')",
    'else',
    "  vim.fn.writefile({ 'ERR:' .. tostring(err) }, os.getenv('NB_CONC_RESULT'))",
    "  vim.cmd('cq!')",
    'end',
  })
  local function spawn_concurrent(extra_env, on_exit)
    local env = vim.fn.environ()
    env.XDG_DATA_HOME = data_concurrent
    env.XDG_CACHE_HOME = vim.fs.joinpath(tmp, 'concurrent-cache')
    env.HOME = vim.env.HOME
    env.JAVA_HOME = nil
    for key, value in pairs(extra_env) do
      env[key] = value
    end
    local cmd = {
      vim.v.progpath,
      '--headless',
      '-u',
      'NONE',
      '--cmd',
      'set rtp^=' .. repo_root,
      '-l',
      worker,
    }
    return vim.system(cmd, { text = true, env = env }, on_exit)
  end
  local done_count = 0
  local results = {}
  local function on_exit(name)
    return function(res)
      done_count = done_count + 1
      results[name] = res
    end
  end
  local res17 = vim.fs.joinpath(tmp, 'conc-17.txt')
  local res21 = vim.fs.joinpath(tmp, 'conc-21.txt')
  local res_nb = vim.fs.joinpath(tmp, 'conc-nb.txt')
  spawn_concurrent({
    NB_CONC_KIND = 'jdk',
    NB_CONC_MAJOR = '17',
    NB_CONC_METADATA = meta17,
    NB_CONC_RESULT = res17,
  }, on_exit('jdk17'))
  spawn_concurrent({
    NB_CONC_KIND = 'jdk',
    NB_CONC_MAJOR = '21',
    NB_CONC_METADATA = meta21,
    NB_CONC_RESULT = res21,
  }, on_exit('jdk21'))
  spawn_concurrent({
    NB_CONC_KIND = 'netbeans',
    NB_CONC_NB_URL = 'https://example.test/netbeans-concurrent.vsix',
    NB_CONC_NB_SHA = sha_nb,
    NB_CONC_RESULT = res_nb,
  }, on_exit('netbeans'))
  local all_done = vim.wait(12000, function()
    return done_count == 3
  end, 30)
  check('concurrent component installers complete', all_done, true)
  check('concurrent JDK 17 process succeeded', results.jdk17 and results.jdk17.code, 0)
  check('concurrent JDK 21 process succeeded', results.jdk21 and results.jdk21.code, 0)
  check('concurrent NetBeans process succeeded', results.netbeans and results.netbeans.code, 0)
  check('concurrent JDK 17 result OK', table.concat(vim.fn.readfile(res17), ''), 'OK')
  check('concurrent JDK 21 result OK', table.concat(vim.fn.readfile(res21), ''), 'OK')
  check('concurrent NetBeans result OK', table.concat(vim.fn.readfile(res_nb), ''), 'OK')
  local concurrent_manifest = manifest.load()
  check('concurrent manifest keeps JDK 17', concurrent_manifest.jdks['17'] ~= nil, true)
  check('concurrent manifest keeps JDK 21', concurrent_manifest.jdks['21'] ~= nil, true)
  check('concurrent manifest keeps NetBeans current', concurrent_manifest.netbeans.current, '32.0.1')
  check(
    'concurrent JDK 17 runtime valid',
    vim.fn.executable(vim.fs.joinpath(paths.jdks, '17', 'bin', 'java')),
    1
  )
  check(
    'concurrent JDK 21 runtime valid',
    vim.fn.executable(vim.fs.joinpath(paths.jdks, '21', 'bin', 'java')),
    1
  )

  -- Per-major recovery must not touch another major's staging/backups
  local data_stage = vim.fs.joinpath(tmp, 'data-stage-isolation')
  vim.env.XDG_DATA_HOME = data_stage
  local stage_paths = state.ensure_data_dirs()
  local active_staging = vim.fs.joinpath(stage_paths.jdks, '.staging-17-active')
  write_file(vim.fs.joinpath(active_staging, 'marker.txt'), { 'active' })
  local backup17 = vim.fs.joinpath(stage_paths.jdks, '17.old-keep')
  fake_jdk(backup17, '17.0.12', 'Temurin')
  write_file(vim.fs.joinpath(backup17, 'marker.txt'), { 'backup-17' })
  local cached21 = vim.fs.joinpath(stage_paths.downloads, 'jdk21-concurrent.tar.gz')
  local c21fd = io.open(cached21, 'wb')
  c21fd:write(io.open(archive21, 'rb'):read('*a'))
  c21fd:close()
  local hold17, hold17_err = installer.acquire_lock('jdk-17', { wait_timeout = 500 })
  check('hold jdk-17 lock for staging probe', hold17_err, nil)
  local installed21 = installer.ensure_jdk({}, {
    major = 21,
    platform = fake_platform,
    no_head = true,
    http_text = function()
      return meta21
    end,
    transport = function()
      return nil, 'cached archive should be reused'
    end,
  })
  if hold17 then
    installer.release_lock(hold17)
  end
  check('ensure JDK 21 works while jdk-17 lock held', installed21 and installed21.major, 21)
  check('ensure JDK 21 preserves active 17 staging', vim.fn.isdirectory(active_staging), 1)
  check('ensure JDK 21 preserves 17 backup', vim.fn.isdirectory(backup17), 1)
  check(
    'ensure JDK 21 did not restore 17 target',
    vim.fn.isdirectory(vim.fs.joinpath(stage_paths.jdks, '17')),
    0
  )
  local recovered17 = installer.ensure_jdk({}, {
    major = 17,
    http_text = function()
      return nil, 'must recover backup offline'
    end,
  })
  check('ensure JDK 17 recovers its own backup', recovered17 and recovered17.home, vim.fs.joinpath(stage_paths.jdks, '17'))
  check('recovered 17 backup removed', vim.fn.isdirectory(backup17), 0)
  check('17 staging cleaned when 17 lock is held', vim.fn.isdirectory(active_staging), 0)
end

local function test_native_lsp_gradle_provisioning()
  local plugin = require('netbeans_lsp')
  local config = require('netbeans_lsp.config')
  local archive17, sha17 = make_tar_jdk('jdk-native-17', 'jdk-17.0.16+8', true, '17.0.16', 'Temurin')
  local archive11, sha11 = make_tar_jdk('jdk-native-11', 'jdk-11.0.25+9', false, '11.0.25', 'Temurin')
  local gradle72 = vim.fs.joinpath(tmp, 'projects', 'gradle-72-target11')
  write_file(vim.fs.joinpath(gradle72, 'build.gradle'), { 'sourceCompatibility = JavaVersion.VERSION_11' })
  write_file(vim.fs.joinpath(gradle72, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-7.2-bin.zip',
  })
  local spec17 = {
    major = 17,
    url = 'https://example.test/jdk-native-17.tar.gz',
    filename = 'jdk-native-17.tar.gz',
    sha256 = sha17,
    version = 'jdk-17.0.16+8',
  }
  local spec11 = {
    major = 11,
    url = 'https://example.test/jdk-native-11.tar.gz',
    filename = 'jdk-native-11.tar.gz',
    sha256 = sha11,
    version = 'jdk-11.0.25+9',
  }
  local function copy_file(source, dest)
    local fd = io.open(dest, 'wb')
    fd:write(io.open(source, 'rb'):read('*a'))
    fd:close()
  end
  local function place_archives(data_env)
    vim.env.XDG_DATA_HOME = data_env
    local paths = state.ensure_data_dirs()
    copy_file(archive17, vim.fs.joinpath(paths.downloads, 'jdk-native-17.tar.gz'))
    copy_file(archive11, vim.fs.joinpath(paths.downloads, 'jdk-native-11.tar.gz'))
    return paths
  end
  local saved_lookup_async = jdk.lookup_temurin_async
  local lookup_calls = {}
  local function install_lookup(delay)
    jdk.lookup_temurin_async = function(major, _, cb)
      lookup_calls[#lookup_calls + 1] = major
      vim.defer_fn(function()
        if major == 17 then
          cb(spec17)
        elseif major == 11 then
          cb(spec11)
        else
          cb(nil, 'unexpected major ' .. tostring(major))
        end
      end, delay)
    end
  end
  local test_launcher = vim.fn.exepath('/bin/sh')
  if test_launcher == '' then
    test_launcher = '/bin/sh'
  end

  -- 1. First open through native LSP entry point defers start until JDK ready
  local data_native = vim.fs.joinpath(tmp, 'data-native-lsp')
  place_archives(data_native)
  local marker = vim.fs.joinpath(tmp, 'native-gradle-marker')
  local fake_nbcode = vim.fs.joinpath(tmp, 'fake-nbcode')
  write_file(fake_nbcode, {
    '#!/bin/sh',
    'userdir=""',
    'prev=""',
    'for arg in "$@"; do',
    '  if [ "$prev" = "--userdir" ]; then userdir="$arg"; fi',
    '  prev="$arg"',
    'done',
    'if [ -n "$userdir" ]; then',
    '  cp "$userdir/config/Preferences/org/netbeans/modules/gradle.properties" "' .. marker .. '" 2>/dev/null || true',
    '  cat "$userdir/config/Services/Platforms/org-netbeans-api-java-Platform/"*.xml > "' .. marker .. '.platform" 2>/dev/null || true',
    'fi',
    'exit 0',
  })
  vim.fn.setfperm(fake_nbcode, 'rwxr-xr-x')
  lookup_calls = {}
  install_lookup(250)
  plugin.setup({
    activation = { trust = false },
    profile = 'core',
    launcher = fake_nbcode,
    jdk_home = fake21,
    progress = false,
    jdk = { scan_system = false, toolchains = false },
  })
  check('native setup configured without error', plugin.config.setup_error, nil)
  check('native default root_dir is wrapped', type(vim.lsp.config['netbeans'].root_dir), 'function')
  local jbuf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(jbuf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
  set_java_filetype(jbuf)
  vim.api.nvim_exec_autocmds('FileType', { buffer = jbuf, modeline = false })
  vim.wait(100)
  check('first Gradle start deferred while provisioning', vim.fn.filereadable(marker), 0)
  check('managed Gradle JDK 17 not installed yet', manifest.load().jdks['17'], nil)
  local marker_ready = vim.wait(9000, function()
    if vim.fn.filereadable(marker) ~= 1 or vim.fn.filereadable(marker .. '.platform') ~= 1 then
      return false
    end
    local pref = read_text(marker) or ''
    local platform = read_text(marker .. '.platform') or ''
    return pref:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil
      and platform:find('jdks/17', 1, true) ~= nil
  end, 20)
  check('native LSP started after provisioning', marker_ready, true)
  local pref_text = marker_ready and read_text(marker) or ''
  check(
    'native client received managed Gradle javaRuntimeId',
    pref_text:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil,
    true
  )
  local platform_text = marker_ready and read_text(marker .. '.platform') or ''
  check(
    'native client registered managed Gradle platform',
    platform_text:find('jdks/17', 1, true) ~= nil,
    true
  )
  check('native provisioning installed managed JDK 17', manifest.load().jdks['17'] ~= nil, true)
  check('native provisioning queried JDK 17 metadata', vim.tbl_contains(lookup_calls, 17), true)
  vim.api.nvim_buf_delete(jbuf, { force = true })

  -- 2. Two Gradle roots needing different majors queue and both resume
  local data_queue = vim.fs.joinpath(tmp, 'data-gradle-queue')
  place_archives(data_queue)
  lookup_calls = {}
  install_lookup(250)
  plugin.setup({
    activation = { trust = false },
    profile = 'core',
    launcher = test_launcher,
    jdk_home = fake21,
    progress = false,
    jdk = { scan_system = false, toolchains = false },
  })
  local root_dir_queue = vim.lsp.config['netbeans'].root_dir
  local buf17 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf17, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
  set_java_filetype(buf17)
  local buf11 = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf11, vim.fs.joinpath(gradle72, 'A.java'))
  set_java_filetype(buf11)
  local resumed17
  local resumed11
  root_dir_queue(buf17, function(root)
    resumed17 = root
  end)
  root_dir_queue(buf11, function(root)
    resumed11 = root
  end)
  vim.wait(100)
  check('queued Gradle roots wait for provisioning', resumed17 == nil and resumed11 == nil, true)
  local both_resumed = vim.wait(12000, function()
    return resumed17 ~= nil and resumed11 ~= nil
  end, 30)
  check('queued Gradle roots both resume', both_resumed, true)
  check('queued root 17 resolved', resumed17, project_dirs['gradle-83'])
  check('queued root 11 resolved', resumed11, gradle72)
  local queue_manifest = manifest.load()
  check('queue installed managed JDK 17', queue_manifest.jdks['17'] ~= nil, true)
  check('queue installed managed JDK 11', queue_manifest.jdks['11'] ~= nil, true)
  check('queue requested JDK 17 metadata', vim.tbl_contains(lookup_calls, 17), true)
  check('queue requested JDK 11 metadata', vim.tbl_contains(lookup_calls, 11), true)
  local cfg_queue = config.resolve({
    profile = 'core',
    auto_install = true,
    jdk = { scan_system = false, toolchains = false, auto_install = true },
  })
  local res17 = jdk.resolve_gradle(cfg_queue, project_dirs['gradle-83'], {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check(
    'queue resolver selects managed JDK 17',
    res17.home,
    vim.fs.joinpath(data_queue, 'nvim', 'netbeans-lsp.nvim', 'jdks', '17')
  )
  local res11 = jdk.resolve_gradle(cfg_queue, gradle72, {
    dirs = {},
    scan_system = false,
    toolchains = false,
    include_env = false,
  })
  check(
    'queue resolver selects managed JDK 11',
    res11.home,
    vim.fs.joinpath(data_queue, 'nvim', 'netbeans-lsp.nvim', 'jdks', '11')
  )
  vim.api.nvim_buf_delete(buf17, { force = true })
  vim.api.nvim_buf_delete(buf11, { force = true })

  -- 3. Explicit cancellation path for a waiting root
  local data_cancel = vim.fs.joinpath(tmp, 'data-gradle-cancel')
  place_archives(data_cancel)
  lookup_calls = {}
  install_lookup(300)
  plugin.setup({
    activation = { trust = false },
    profile = 'core',
    launcher = test_launcher,
    jdk_home = fake21,
    progress = false,
    jdk = { scan_system = false, toolchains = false },
  })
  local root_dir_cancel = vim.lsp.config['netbeans'].root_dir
  local buf_cancel = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf_cancel, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
  set_java_filetype(buf_cancel)
  local cancel_resumed = false
  local notes = {}
  local saved_notify = vim.notify
  vim.notify = function(msg)
    notes[#notes + 1] = msg
  end
  root_dir_cancel(buf_cancel, function(root)
    if root ~= nil then
      cancel_resumed = true
    end
  end)
  local cancel_started = vim.wait(2000, function()
    return #lookup_calls > 0
  end, 20)
  check('cancellation provisioning started', cancel_started, true)
  installer.cancel()
  local cancel_settled = vim.wait(3000, function()
    return not installer.is_installing()
  end, 20)
  check('cancelled provisioning settles', cancel_settled, true)
  vim.wait(150)
  vim.notify = saved_notify
  check('cancelled root does not start client', cancel_resumed, false)
  local saw_cancel = false
  for _, note in ipairs(notes) do
    if tostring(note):find('cancelled', 1, true) then
      saw_cancel = true
    end
  end
  check('cancelled provisioning reports explicitly', saw_cancel, true)
  check('cancelled provisioning installed nothing', manifest.load().jdks['17'], nil)
  local probe_lock, probe_lock_err = installer.acquire_lock('jdk-17', { wait_timeout = 200 })
  check('cancelled provisioning releases lock', probe_lock_err, nil)
  if probe_lock then
    installer.release_lock(probe_lock)
  end
  vim.api.nvim_buf_delete(buf_cancel, { force = true })
  jdk.lookup_temurin_async = saved_lookup_async
end

local function test_root_policy_preflight_and_cancellation()
  local plugin = require('netbeans_lsp')
  local config = require('netbeans_lsp.config')
  local archive17, sha17 = make_tar_jdk('jdk-policy-17', 'jdk-17.0.16+8', true, '17.0.16', 'Temurin')
  local spec17 = {
    major = 17,
    url = 'https://example.test/jdk-policy-17.tar.gz',
    filename = 'jdk-policy-17.tar.gz',
    sha256 = sha17,
    version = 'jdk-17.0.16+8',
  }
  local function copy_file(source, dest)
    local fd = io.open(dest, 'wb')
    fd:write(io.open(source, 'rb'):read('*a'))
    fd:close()
  end
  local function place_archive17(data_env)
    vim.env.XDG_DATA_HOME = data_env
    local paths = state.ensure_data_dirs()
    copy_file(archive17, vim.fs.joinpath(paths.downloads, 'jdk-policy-17.tar.gz'))
    return paths
  end
  local function make_fake_launcher(path, marker)
    write_file(path, {
      '#!/bin/sh',
      'userdir=""',
      'prev=""',
      'for arg in "$@"; do',
      '  if [ "$prev" = "--userdir" ]; then userdir="$arg"; fi',
      '  prev="$arg"',
      'done',
      'if [ -n "$userdir" ]; then',
      '  cp "$userdir/config/Preferences/org/netbeans/modules/gradle.properties" "' .. marker .. '" 2>/dev/null || true',
      '  cat "$userdir/config/Services/Platforms/org-netbeans-api-java-Platform/"*.xml > "' .. marker .. '.platform" 2>/dev/null || true',
      'fi',
      'exit 0',
    })
    vim.fn.setfperm(path, 'rwxr-xr-x')
  end
  local saved_lookup_async = jdk.lookup_temurin_async
  local lookup17_calls = {}
  local function patch_lookup(delay, handle21)
    jdk.lookup_temurin_async = function(major, _, cb)
      if major == 21 and handle21 then
        cb(handle21)
        return
      end
      lookup17_calls[#lookup17_calls + 1] = major
      vim.defer_fn(function()
        if major == 17 then
          cb(spec17)
        else
          cb(nil, 'unexpected major ' .. tostring(major))
        end
      end, delay)
    end
  end
  local test_launcher = vim.fn.exepath('/bin/sh')
  if test_launcher == '' then
    test_launcher = '/bin/sh'
  end

  -- 1. Plugin opts.root_markers override preflight through native LSP
  do
    local data_rm = vim.fs.joinpath(tmp, 'data-policy-root-markers')
    place_archive17(data_rm)
    local marker = vim.fs.joinpath(tmp, 'policy-root-markers-marker')
    local fake = vim.fs.joinpath(tmp, 'policy-nbcode-rootmarkers')
    make_fake_launcher(fake, marker)
    lookup17_calls = {}
    patch_lookup(250)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
      lsp = { root_markers = { 'settings.gradle' } },
    })
    check('root_markers override preserved', vim.inspect(vim.lsp.config['netbeans'].root_markers), vim.inspect({ 'settings.gradle' }))
    check('root_markers override gets preflight root_dir', type(vim.lsp.config['netbeans'].root_dir), 'function')
    check('root_markers override policy preserved', plugin.config.root_policy.mode, 'root_markers')
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(buf)
    vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
    vim.wait(100)
    check('root_markers client deferred until JDK ready', vim.fn.filereadable(marker), 0)
    local ready = vim.wait(9000, function()
      if vim.fn.filereadable(marker) ~= 1 or vim.fn.filereadable(marker .. '.platform') ~= 1 then
        return false
      end
      local pref = read_text(marker) or ''
      return pref:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil
    end, 20)
    check('root_markers native LSP starts after provisioning', ready, true)
    check('root_markers provisioning requested JDK 17', vim.tbl_contains(lookup17_calls, 17), true)
    vim.api.nvim_buf_delete(buf, { force = true })
  end

  -- 2. Plugin opts.root_dir string override preflight through native LSP
  do
    local data_rd = vim.fs.joinpath(tmp, 'data-policy-root-dir')
    place_archive17(data_rd)
    local marker = vim.fs.joinpath(tmp, 'policy-root-dir-marker')
    local fake = vim.fs.joinpath(tmp, 'policy-nbcode-rootdir')
    make_fake_launcher(fake, marker)
    lookup17_calls = {}
    patch_lookup(250)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
      lsp = { root_dir = project_dirs['gradle-83'] },
    })
    check('root_dir string override policy preserved', plugin.config.root_policy.root_dir, project_dirs['gradle-83'])
    check('root_dir string override gets preflight wrapper', type(vim.lsp.config['netbeans'].root_dir), 'function')
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(tmp, 'outside-project', 'A.java'))
    set_java_filetype(buf)
    vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
    vim.wait(100)
    check('root_dir override client deferred until JDK ready', vim.fn.filereadable(marker), 0)
    local ready = vim.wait(9000, function()
      if vim.fn.filereadable(marker) ~= 1 or vim.fn.filereadable(marker .. '.platform') ~= 1 then
        return false
      end
      local pref = read_text(marker) or ''
      return pref:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil
    end, 20)
    check('root_dir override native LSP starts after provisioning', ready, true)
    check('root_dir override provisioning requested JDK 17', vim.tbl_contains(lookup17_calls, 17), true)
    vim.api.nvim_buf_delete(buf, { force = true })
  end

  -- 3. Deferred user root_dir callback semantics preserved with preflight
  do
    local data_fn = vim.fs.joinpath(tmp, 'data-policy-root-fn')
    place_archive17(data_fn)
    local user_callback
    local user_calls = 0
    lookup17_calls = {}
    patch_lookup(250)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = test_launcher,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
      lsp = {
        root_dir = function(_, on_dir)
          user_calls = user_calls + 1
          user_callback = on_dir
        end,
      },
    })
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(buf)
    local resumed
    vim.lsp.config['netbeans'].root_dir(buf, function(root)
      resumed = root
    end)
    check('deferred user root_dir called once', user_calls, 1)
    check('deferred user root_dir on_dir not called early', resumed, nil)
    vim.wait(100)
    check('deferred user root_dir does not provision before callback', #lookup17_calls, 0)
    user_callback(project_dirs['gradle-83'])
    local ready = vim.wait(9000, function()
      return resumed ~= nil
    end, 20)
    check('deferred user root_dir resumes after provisioning', ready, true)
    check('deferred user root_dir returns configured root', resumed, project_dirs['gradle-83'])
    check('deferred user root_dir provisioning requested JDK 17', vim.tbl_contains(lookup17_calls, 17), true)
    vim.api.nvim_buf_delete(buf, { force = true })
  end

  -- 4. Disabling NetBeans while waiting prevents continuation spawn
  do
    local data_disable = vim.fs.joinpath(tmp, 'data-policy-disable')
    place_archive17(data_disable)
    local marker = vim.fs.joinpath(tmp, 'policy-disable-marker')
    local fake = vim.fs.joinpath(tmp, 'policy-nbcode-disable')
    make_fake_launcher(fake, marker)
    lookup17_calls = {}
    patch_lookup(300)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
    })
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(buf)
    vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
    local started = vim.wait(2000, function()
      return #lookup17_calls > 0
    end, 20)
    check('disable scenario provisioning started', started, true)
    vim.lsp.enable('netbeans', false)
    local settled = vim.wait(7000, function()
      return not installer.is_installing() and manifest.load().jdks['17'] ~= nil
    end, 20)
    check('disable scenario provisioning finishes', settled, true)
    vim.wait(250)
    check('disabled NetBeans does not spawn launcher', vim.fn.filereadable(marker), 0)
    vim.lsp.enable('netbeans')
    vim.api.nvim_buf_delete(buf, { force = true })
  end

  -- 5. Superseded setup and stale buffer while waiting skip continuation
  do
    local data_supersede = vim.fs.joinpath(tmp, 'data-policy-supersede')
    place_archive17(data_supersede)
    local marker = vim.fs.joinpath(tmp, 'policy-supersede-marker')
    local fake = vim.fs.joinpath(tmp, 'policy-nbcode-supersede')
    make_fake_launcher(fake, marker)
    lookup17_calls = {}
    patch_lookup(300)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
    })
    local root_fn_a = vim.lsp.config['netbeans'].root_dir
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(buf)
    local old_resumed = false
    root_fn_a(buf, function()
      old_resumed = true
    end)
    local started = vim.wait(2000, function()
      return #lookup17_calls > 0
    end, 20)
    check('superseded setup scenario started', started, true)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = test_launcher,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
    })
    local settled = vim.wait(7000, function()
      return not installer.is_installing() and manifest.load().jdks['17'] ~= nil
    end, 20)
    check('superseded setup provisioning finishes', settled, true)
    vim.wait(150)
    check('superseded setup continuation skipped', old_resumed, false)
    check('superseded setup does not spawn launcher', vim.fn.filereadable(marker), 0)
    vim.api.nvim_buf_delete(buf, { force = true })

    local data_stale = vim.fs.joinpath(tmp, 'data-policy-stale')
    place_archive17(data_stale)
    lookup17_calls = {}
    patch_lookup(300)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = test_launcher,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
    })
    local root_fn_b = vim.lsp.config['netbeans'].root_dir
    local stale_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(stale_buf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(stale_buf)
    local stale_resumed = false
    root_fn_b(stale_buf, function()
      stale_resumed = true
    end)
    local stale_started = vim.wait(2000, function()
      return #lookup17_calls > 0
    end, 20)
    check('stale buffer scenario started', stale_started, true)
    vim.api.nvim_buf_delete(stale_buf, { force = true })
    local stale_settled = vim.wait(7000, function()
      return not installer.is_installing() and manifest.load().jdks['17'] ~= nil
    end, 20)
    check('stale buffer provisioning finishes', stale_settled, true)
    vim.wait(150)
    check('stale buffer continuation skipped', stale_resumed, false)
  end

  -- 6. :NbCancel clears Gradle queue/retry even when another installer is busy
  do
    local data_busy = vim.fs.joinpath(tmp, 'data-policy-cancel-busy')
    place_archive17(data_busy)
    local spec21 = {
      major = 21,
      url = 'https://example.test/stub-21.tar.gz',
      filename = 'stub-21.tar.gz',
      sha256 = string.rep('a', 64),
      version = 'jdk-21.0.2+1',
    }
    local stub_cb
    lookup17_calls = {}
    patch_lookup(250, spec21)
    local stub_done = false
    installer.ensure_jdk_async({}, {
      major = 21,
      platform = fake_platform,
      no_head = true,
      async_transport = function(_, part_path, _, cb)
        stub_cb = cb
        local fd = io.open(part_path, 'wb')
        fd:write(string.rep('x', 100))
        fd:close()
        return { kill = function() end }
      end,
    }, function()
      stub_done = true
    end)
    local busy = vim.wait(2000, function()
      return stub_cb ~= nil
    end, 20)
    check('busy installer stub active', busy, true)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = test_launcher,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
    })
    local root_fn_busy = vim.lsp.config['netbeans'].root_dir
    local busy_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(busy_buf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(busy_buf)
    local busy_resumed = false
    root_fn_busy(busy_buf, function()
      busy_resumed = true
    end)
    vim.wait(250)
    check('queued Gradle request waits behind busy installer', #lookup17_calls, 0)
    local notes = {}
    local saved_notify = vim.notify
    vim.notify = function(msg)
      notes[#notes + 1] = msg
    end
    vim.cmd('NbCancel')
    vim.notify = saved_notify
    if stub_cb then
      stub_cb(nil, 'download cancelled')
    end
    local released = vim.wait(2000, function()
      return not installer.is_installing()
    end, 20)
    check('busy installer released', released, true)
    vim.wait(500)
    check('cancelled queued Gradle request never starts', #lookup17_calls, 0)
    check(
      'cancelled queued Gradle request does not install',
      vim.fn.isdirectory(vim.fs.joinpath(data_busy, 'nvim', 'netbeans-lsp.nvim', 'jdks', '17')),
      0
    )
    check('cancelled queued Gradle callback not resumed', busy_resumed, false)
    local saw_cancel = false
    for _, note in ipairs(notes) do
      if tostring(note):find('cancel', 1, true) then
        saw_cancel = true
      end
    end
    check('queued Gradle cancellation notified', saw_cancel, true)
    vim.api.nvim_buf_delete(busy_buf, { force = true })
  end

  -- 7. root_dir callback returning nil falls back to configured root_markers
  do
    local data_nil = vim.fs.joinpath(tmp, 'data-policy-nil-markers')
    place_archive17(data_nil)
    local marker = vim.fs.joinpath(tmp, 'policy-nil-marker')
    local fake = vim.fs.joinpath(tmp, 'policy-nbcode-nil')
    make_fake_launcher(fake, marker)
    lookup17_calls = {}
    patch_lookup(250)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
      lsp = {
        root_dir = function(_, cb)
          cb(nil)
        end,
        root_markers = { 'settings.gradle' },
      },
    })
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(buf)
    vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
    vim.wait(100)
    check('nil root_dir fallback client deferred', vim.fn.filereadable(marker), 0)
    local ready = vim.wait(9000, function()
      if vim.fn.filereadable(marker) ~= 1 or vim.fn.filereadable(marker .. '.platform') ~= 1 then
        return false
      end
      local pref = read_text(marker) or ''
      return pref:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil
    end, 20)
    check('nil root_dir fallback started after provisioning', ready, true)
    check('nil root_dir fallback requested JDK 17', vim.tbl_contains(lookup17_calls, 17), true)
    vim.api.nvim_buf_delete(buf, { force = true })

    local plain_dir = vim.fs.joinpath(tmp, 'plain-no-marker')
    vim.fn.mkdir(plain_dir, 'p')
    local plain_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(plain_buf, vim.fs.joinpath(plain_dir, 'A.java'))
    set_java_filetype(plain_buf)
    local lookup_before = #lookup17_calls
    local called = {}
    vim.lsp.config['netbeans'].root_dir(plain_buf, function(dir)
      called[#called + 1] = { dir = dir }
    end)
    check('nil root_dir without marker fallback forwards nil once', #called, 1)
    check('nil root_dir without marker fallback value is nil', called[1] and called[1].dir, nil)
    vim.wait(100)
    check('nil root_dir without marker fallback does not provision', #lookup17_calls, lookup_before)
    vim.api.nvim_buf_delete(plain_buf, { force = true })
  end

  -- 8. Delayed user root_dir results validate disable/setup before forwarding
  do
    local data_delayed = vim.fs.joinpath(tmp, 'data-policy-delayed-guard')
    place_archive17(data_delayed)
    local marker = vim.fs.joinpath(tmp, 'policy-delayed-marker')
    local fake = vim.fs.joinpath(tmp, 'policy-nbcode-delayed')
    make_fake_launcher(fake, marker)
    local user_cb
    lookup17_calls = {}
    patch_lookup(250)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
      lsp = {
        root_dir = function(_, on_dir)
          user_cb = on_dir
        end,
      },
    })
    local plain_dir = vim.fs.joinpath(tmp, 'plain-delayed-root')
    vim.fn.mkdir(plain_dir, 'p')
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(plain_dir, 'A.java'))
    set_java_filetype(buf)
    local resumed = false
    vim.lsp.config['netbeans'].root_dir(buf, function()
      resumed = true
    end)
    check('delayed guard captured user callback', type(user_cb), 'function')
    vim.lsp.enable('netbeans', false)
    user_cb(plain_dir)
    vim.wait(150)
    check('delayed non-Gradle root dropped after disable', resumed, false)
    check('delayed non-Gradle root no launcher after disable', vim.fn.filereadable(marker), 0)
    vim.lsp.enable('netbeans')
    vim.api.nvim_buf_delete(buf, { force = true })

    local user_cb2
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
      lsp = {
        root_dir = function(_, on_dir)
          user_cb2 = on_dir
        end,
      },
    })
    local buf2 = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf2, vim.fs.joinpath(plain_dir, 'B.java'))
    set_java_filetype(buf2)
    local resumed2 = false
    vim.lsp.config['netbeans'].root_dir(buf2, function()
      resumed2 = true
    end)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = test_launcher,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
    })
    user_cb2(plain_dir)
    vim.wait(150)
    check('delayed root dropped after setup replacement', resumed2, false)
    vim.api.nvim_buf_delete(buf2, { force = true })
  end

  -- 9. Cancelled old job callback cannot consume newer queued request
  do
    local data_retry = vim.fs.joinpath(tmp, 'data-policy-retry')
    place_archive17(data_retry)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = test_launcher,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
    })
    local original_ensure = installer.ensure_jdk_async
    local original_is_installing = installer.is_installing
    local original_cancel = installer.cancel
    local stub_calls = {}
    local busy = false
    installer.ensure_jdk_async = function(_, opts, cb)
      stub_calls[#stub_calls + 1] = { opts = opts, cb = cb }
      busy = true
    end
    installer.is_installing = function()
      return busy
    end
    installer.cancel = function() end

    local root_fn_retry = vim.lsp.config['netbeans'].root_dir
    local buf1 = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf1, vim.fs.joinpath(project_dirs['gradle-83'], 'A.java'))
    set_java_filetype(buf1)
    local resumed1 = false
    root_fn_retry(buf1, function()
      resumed1 = true
    end)
    check('retry test first job started', #stub_calls, 1)
    check('retry test first job major 17', stub_calls[1] and stub_calls[1].opts.major, 17)
    vim.cmd('NbCancel')
    local buf2 = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf2, vim.fs.joinpath(project_dirs['gradle-83'], 'B.java'))
    set_java_filetype(buf2)
    local resumed2 = false
    local resumed2_root
    root_fn_retry(buf2, function(root)
      resumed2 = true
      resumed2_root = root
    end)
    check('retry test new job waits for old draining', #stub_calls, 1)
    vim.wait(250)
    check('retry test new job still waits', #stub_calls, 1)
    stub_calls[1].cb(nil, 'installation cancelled')
    vim.wait(50)
    busy = false
    local started2 = vim.wait(2500, function()
      return #stub_calls >= 2
    end, 20)
    check('retry test new job starts after old completes', started2, true)
    if #stub_calls >= 2 then
      check('retry test second job major 17', stub_calls[2].opts.major, 17)
      stub_calls[2].cb({ home = '/fake/jdk17', major = 17, source = 'managed (17)' }, nil)
    end
    local resumed_ok = vim.wait(2000, function()
      return resumed2
    end, 20)
    check('retry test new root resumes', resumed_ok, true)
    check('retry test new root path', resumed2_root, project_dirs['gradle-83'])
    check('retry test cancelled old root not resumed', resumed1, false)
    installer.ensure_jdk_async = original_ensure
    installer.is_installing = original_is_installing
    installer.cancel = original_cancel
    vim.api.nvim_buf_delete(buf1, { force = true })
    vim.api.nvim_buf_delete(buf2, { force = true })
  end

  -- 10. Delayed root_dir result delivered from a libuv fast callback
  do
    local data_uv = vim.fs.joinpath(tmp, 'data-policy-uv-callback')
    place_archive17(data_uv)
    local marker = vim.fs.joinpath(tmp, 'policy-uv-marker')
    local fake = vim.fs.joinpath(tmp, 'policy-nbcode-uv')
    make_fake_launcher(fake, marker)
    lookup17_calls = {}
    patch_lookup(250)
    plugin.setup({
    activation = { trust = false },
      profile = 'core',
      launcher = fake,
      jdk_home = fake21,
      progress = false,
      jdk = { scan_system = false, toolchains = false },
      lsp = {
        root_dir = function(_, on_dir)
          vim.uv.fs_stat(project_dirs['gradle-83'], function(err)
            if not err then
              on_dir(project_dirs['gradle-83'])
            end
          end)
        end,
      },
    })
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(tmp, 'uv-outside', 'A.java'))
    set_java_filetype(buf)
    local errors = {}
    local saved_notify = vim.notify
    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR or tostring(msg):find('E5560', 1, true) then
        errors[#errors + 1] = msg
      end
    end
    vim.api.nvim_exec_autocmds('FileType', { buffer = buf, modeline = false })
    local ready = vim.wait(9000, function()
      if vim.fn.filereadable(marker) ~= 1 or vim.fn.filereadable(marker .. '.platform') ~= 1 then
        return false
      end
      local pref = read_text(marker) or ''
      return pref:find('javaRuntimeId=netbeans_lsp_jdk_17', 1, true) ~= nil
    end, 20)
    vim.notify = saved_notify
    check('libuv fast callback root_dir starts after provisioning', ready, true)
    check('libuv fast callback caused no fast-event errors', #errors, 0)
    check('libuv fast callback provisioning requested JDK 17', vim.tbl_contains(lookup17_calls, 17), true)
    vim.api.nvim_buf_delete(buf, { force = true })
  end

  jdk.lookup_temurin_async = saved_lookup_async
end

test_detection()
test_requirements()
test_resolvers()
test_managed_jdk_install()
test_setup_integration()
test_validation_safety()
test_gradle_gating_and_background()
test_manifest_concurrency_and_staging_isolation()
test_native_lsp_gradle_provisioning()
test_root_policy_preflight_and_cancellation()

vim.env.HOME = saved_env.HOME
vim.env.JAVA_HOME = saved_env.JAVA_HOME
vim.env.XDG_DATA_HOME = saved_env.XDG_DATA_HOME
vim.env.XDG_CACHE_HOME = saved_env.XDG_CACHE_HOME
vim.env.XDG_CONFIG_HOME = saved_env.XDG_CONFIG_HOME
vim.env.PATH = saved_env.PATH
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('JDK PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d JDK checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
