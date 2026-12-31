--- Focused checks for streaming main Maven/Gradle compilation into the run panel.
--- Run with isolated state, e.g.:
---   TMP=$(mktemp -d); XDG_CONFIG_HOME=$TMP/c XDG_DATA_HOME=$TMP/d \
---   XDG_STATE_HOME=$TMP/s XDG_CACHE_HOME=$TMP/x NVIM_LOG_FILE=$TMP/nvim.log \
---   nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/dap_stream.lua

local config = require('netbeans_lsp.config')
local dap_int = require('netbeans_lsp.integrations.dap')
local activation = require('netbeans_lsp.activation')
local panel = require('netbeans_lsp.run_panel')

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

local function contains(name, text, needle)
  check_true(name, type(text) == 'string' and text:find(needle, 1, true) ~= nil)
end

local function lacks(name, text, needle)
  check_true(name, type(text) ~= 'string' or text:find(needle, 1, true) == nil)
end

local function wait_until(pred, desc, timeout)
  local ok = vim.wait(timeout or 10000, pred, 10)
  if not ok then
    failures = failures + 1
    io.stdout:write('FAIL timeout: ' .. desc .. '\n')
  end
  return ok
end

local function shq(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, 'p')
tmp = vim.uv.fs_realpath(tmp) or tmp

local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
end

local function write_exec(path, lines)
  write(path, lines)
  vim.fn.setfperm(path, 'rwxr-xr-x')
end

local function fake_jdk(name)
  local home = vim.fs.joinpath(tmp, name)
  write(vim.fs.joinpath(home, 'release'), {
    'JAVA_VERSION="21.0.9"',
    'IMPLEMENTOR="TestVendor"',
  })
  write_exec(vim.fs.joinpath(home, 'bin', 'java'), { '#!/bin/sh', 'exit 0' })
  return home
end

local jdk_home = fake_jdk('fake-jdk')
local java_log = vim.fs.joinpath(tmp, 'debug-java.log')
local fake_java = vim.fs.joinpath(tmp, 'fake-java')
write_exec(fake_java, {
  '#!/bin/sh',
  'printf "%s\\n" "$@" > ' .. shq(java_log),
  'exec sleep 10',
})

local captured = {}
local captured_main = {}
local fake_dap = {
  adapters = {},
  configurations = {},
  listeners = {
    after = { event_terminated = {}, event_exited = {} },
  },
  run = function(cfg)
    captured[#captured + 1] = cfg
    if cfg.mainClass then
      captured_main[cfg.mainClass] = cfg
    end
  end,
}
package.loaded['dap'] = fake_dap

local cfg = config.resolve({
  profile = 'core',
  dap = { enabled = true, java_path = fake_java },
  maven_jdk = jdk_home,
  gradle_jdk = jdk_home,
})
dap_int.setup(cfg)
activation.save_trust({ projects = {} })

local next_port = 61000
local function add_session(root)
  next_port = next_port + 1
  dap_int._sessions()[#dap_int._sessions() + 1] = {
    debug_port = next_port,
    ls_port = next_port - 1000,
    root_dir = root,
  }
end

local function load_java(path)
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  return buf
end

local function add_java_source(root, rel, pkg, class_name)
  local path = vim.fs.joinpath(root, rel)
  write(path, {
    'package ' .. pkg .. ';',
    'public class ' .. class_name .. ' {',
    '  public static void main(String[] args) {}',
    '}',
  })
  return load_java(path)
end

local function make_maven_root(name, main_class)
  local root = vim.fs.joinpath(tmp, name)
  vim.fn.mkdir(vim.fs.joinpath(root, 'target', 'classes', 'demo'), 'p')
  write(vim.fs.joinpath(root, 'pom.xml'), { '<project/>' })
  write(vim.fs.joinpath(root, 'target', 'classes', 'demo', main_class .. '.class'), { 'fake' })
  local pkg, cls = main_class:match('^(.+)%.([^.]+)$')
  local buf = add_java_source(root, 'src/main/java/demo/' .. cls .. '.java', pkg, cls)
  activation.set_trust(root, true)
  add_session(root)
  return root, buf
end

local function make_gradle_root(name, main_class)
  local root = vim.fs.joinpath(tmp, name)
  vim.fn.mkdir(vim.fs.joinpath(root, 'build', 'classes', 'java', 'main'), 'p')
  vim.fn.mkdir(vim.fs.joinpath(root, 'build', 'resources', 'main'), 'p')
  write(vim.fs.joinpath(root, 'settings.gradle'), { "rootProject.name = 'gradle-test'" })
  write(vim.fs.joinpath(root, 'build.gradle'), { '' })
  write(vim.fs.joinpath(root, 'gradle', 'wrapper', 'gradle-wrapper.properties'), {
    'distributionUrl=https\\://services.gradle.org/distributions/gradle-8.8-bin.zip',
  })
  local pkg, cls = main_class:match('^(.+)%.([^.]+)$')
  local buf = add_java_source(root, 'src/main/java/demo/' .. cls .. '.java', pkg, cls)
  activation.set_trust(root, true)
  add_session(root)
  return root, buf
end

local maven_live_script = function(dep_jar, token)
  return {
    '#!/bin/sh',
    'printf "%s\\n" "$*" >> "$(dirname "$0")/mvnw.log"',
    'goal=""',
    'out=""',
    'for a in "$@"; do',
    '  case "$a" in',
    '    -Dmdep.outputFile=*) out="${a#-Dmdep.outputFile=}";;',
    '    compile|test-compile|test) goal="$a";;',
    '    dependency:build-classpath) goal="classpath";;',
    '  esac',
    'done',
    'if [ "$goal" = "compile" ]; then',
    '  printf ' .. shq(token .. '_START\\n'),
    '  printf ' .. shq(token .. '_STDERR\\n') .. ' >&2',
    '  sleep 1',
    '  printf ' .. shq(token .. '_DONE\\n'),
    '  exit 0',
    'fi',
    'if [ "$goal" = "classpath" ]; then',
    '  printf ' .. shq(token .. '_CP_SHOULD_NOT_STREAM\\n'),
    '  sleep 1',
    '  printf "%s" ' .. shq(dep_jar) .. ' > "$out"',
    '  exit 0',
    'fi',
    'exit 0',
  }
end

local function gradle_live_script(dep_jar, token)
  return {
    '#!/bin/sh',
    'printf "%s\\n" "$*" >> "$(dirname "$0")/gradlew.log"',
    'case " $* " in',
    '  *" compileJava "*) task=compile;;',
    '  *" nbLspPrintClasspath "*) task=classpath;;',
    '  *) task=other;;',
    'esac',
    'if [ "$task" = "compile" ]; then',
    '  printf ' .. shq(token .. '_START\\n'),
    '  printf ' .. shq(token .. '_STDERR\\n') .. ' >&2',
    '  sleep 1',
    '  printf ' .. shq(token .. '_DONE\\n'),
    '  exit 0',
    'fi',
    'if [ "$task" = "classpath" ]; then',
    '  printf ' .. shq(token .. '_CP_SHOULD_NOT_STREAM\\n'),
    '  sleep 1',
    '  printf "NB_CLASSPATH:%s\\n" ' .. shq(dep_jar),
    '  exit 0',
    'fi',
    'exit 0',
  }
end

local function panel_text()
  local st = panel._state()
  if not st.buf or not vim.api.nvim_buf_is_valid(st.buf) then
    return ''
  end
  return table.concat(vim.api.nvim_buf_get_lines(st.buf, 0, -1, false), '\n')
end

local function latest_run(name)
  local runs = panel._state().runs
  for i = #runs, 1, -1 do
    if runs[i].name == name then
      return runs[i]
    end
  end
  return nil
end

local notes = {}
local orig_notify = vim.notify
vim.notify = function(msg, level)
  notes[#notes + 1] = { msg = tostring(msg), level = level }
end

local function has_note(needle)
  for _, note in ipairs(notes) do
    if note.msg:find(needle, 1, true) then
      return true
    end
  end
  return false
end

-- Maven live compile/classpath streaming --------------------------------------
local maven_live, maven_live_buf = make_maven_root('maven-live', 'demo.MavenApp')
local maven_dep_jar = vim.fs.joinpath(tmp, 'maven-dep.jar')
write(maven_dep_jar, {})
write_exec(vim.fs.joinpath(maven_live, 'mvnw'), maven_live_script(maven_dep_jar, 'MAVEN_LIVE'))
notes = {}
check_true('maven main launch started', dap_int.run({
  bufnr = maven_live_buf,
  root = maven_live,
  main_class = 'demo.MavenApp',
  debug = true,
}))
wait_until(function()
  local run = latest_run('demo.MavenApp')
  return run and run.status == 'compiling' and panel_text():find('MAVEN_LIVE_START', 1, true) ~= nil
    and panel_text():find('MAVEN_LIVE_STDERR', 1, true) ~= nil
end, 'maven compile output visible while running')
local maven_run = latest_run('demo.MavenApp')
check('maven live run exists', maven_run ~= nil, true)
check('maven panel is open', panel.is_open(), true)
check('maven compile still running while output visible', maven_run and maven_run.status, 'compiling')
check('maven dap not launched before compile completes', captured_main['demo.MavenApp'], nil)
check('maven live panel does not show done yet', panel_text():find('MAVEN_LIVE_DONE', 1, true), nil)
wait_until(function()
  local run = latest_run('demo.MavenApp')
  return run and run.status == 'resolving classpath'
end, 'maven classpath phase')
check('maven classpath phase before dap launch', captured_main['demo.MavenApp'], nil)
lacks('maven classpath output is not streamed into panel', panel_text(), 'MAVEN_CP_SHOULD_NOT_STREAM')
wait_until(function()
  return captured_main['demo.MavenApp'] ~= nil
end, 'maven dap launch')
wait_until(function()
  local run = latest_run('demo.MavenApp')
  return run and run.status == 'launching'
end, 'maven launching status')
local maven_cfg = captured_main['demo.MavenApp']
maven_run = latest_run('demo.MavenApp')
check('maven status launching', maven_run and maven_run.status, 'launching')
check('maven launch remains active for next phase', maven_run and maven_run.active, true)
contains('maven panel has done line', panel_text(), 'MAVEN_LIVE_DONE')
contains('maven panel has start line', panel_text(), 'MAVEN_LIVE_START')
lacks('maven panel excludes classpath command output', panel_text(), 'MAVEN_CP_SHOULD_NOT_STREAM')
check_true('maven launcher invoked', vim.fn.filereadable(vim.fs.joinpath(maven_live, 'mvnw.log')) == 1)
local maven_log = table.concat(vim.fn.readfile(vim.fs.joinpath(maven_live, 'mvnw.log')), '\n')
contains('maven log has compile', maven_log, ' compile')
contains('maven log has classpath goal', maven_log, 'dependency:build-classpath')
contains('maven main classpath requests runtime scope', maven_log, '-DincludeScope=runtime')
lacks('maven main classpath excludes test scope', maven_log, '-DincludeScope=test')
check_true('maven config launched', maven_cfg ~= nil)
if maven_cfg then
  check('maven config mainClass', maven_cfg.mainClass, 'demo.MavenApp')
  check_true('maven classpath has target/classes', vim.tbl_contains(maven_cfg.classPaths, vim.fs.joinpath(maven_live, 'target', 'classes')))
  check_true('maven classpath has dependency jar', vim.tbl_contains(maven_cfg.classPaths, maven_dep_jar))
end

-- Maven compile failure diagnostics ------------------------------------------
local maven_fail, maven_fail_buf = make_maven_root('maven-fail', 'demo.FailApp')
write_exec(vim.fs.joinpath(maven_fail, 'mvnw'), {
  '#!/bin/sh',
  'printf "%s\\n" "$*" >> "$(dirname "$0")/mvnw.log"',
  'for a in "$@"; do case "$a" in compile) goal=compile;; dependency:build-classpath) goal=classpath;; esac; done',
  'if [ "$goal" = "compile" ]; then',
  '  printf "MAVEN_FAIL_START\\n"',
  '  printf "MAVEN_FAIL_DETAIL\\n" >&2',
  '  exit 2',
  'fi',
  'if [ "$goal" = "classpath" ]; then echo classpath >> "$(dirname "$0")/mvnw.log"; exit 0; fi',
  'exit 0',
})
notes = {}
check_true('maven failing launch started', dap_int.run({
  bufnr = maven_fail_buf,
  root = maven_fail,
  main_class = 'demo.FailApp',
  debug = false,
}))
wait_until(function()
  local run = latest_run('demo.FailApp')
  return run and run.status == 'compile failed' and not run.active
end, 'maven compile failure')
contains('maven failure log has stdout', panel_text(), 'MAVEN_FAIL_START')
contains('maven failure log has stderr', panel_text(), 'MAVEN_FAIL_DETAIL')
contains('maven failure panel summary', panel_text(), '[compile failed: exit code 2]')
check('maven failed run does not launch dap', captured_main['demo.FailApp'], nil)
check_true('maven failure diagnostics notified', has_note('compilation failed:') and has_note('MAVEN_FAIL_DETAIL'))
local maven_fail_log = table.concat(vim.fn.readfile(vim.fs.joinpath(maven_fail, 'mvnw.log')), '\n')
lacks('maven compile failure skips classpath', maven_fail_log, 'dependency:build-classpath')

-- Maven classpath failure diagnostics ----------------------------------------
local maven_cpfail, maven_cpfail_buf = make_maven_root('maven-cpfail', 'demo.CpFailApp')
write_exec(vim.fs.joinpath(maven_cpfail, 'mvnw'), {
  '#!/bin/sh',
  'printf "%s\\n" "$*" >> "$(dirname "$0")/mvnw.log"',
  'for a in "$@"; do case "$a" in compile) goal=compile;; dependency:build-classpath) goal=classpath;; esac; done',
  'if [ "$goal" = "compile" ]; then printf "MAVEN_CPFAIL_COMPILE\\n"; exit 0; fi',
  'if [ "$goal" = "classpath" ]; then printf "MAVEN_CPFAIL_DETAIL\\n" >&2; exit 3; fi',
  'exit 0',
})
notes = {}
check_true('maven classpath failure launch started', dap_int.run({
  bufnr = maven_cpfail_buf,
  root = maven_cpfail,
  main_class = 'demo.CpFailApp',
  debug = false,
}))
wait_until(function()
  local run = latest_run('demo.CpFailApp')
  return run and run.status == 'classpath failed' and not run.active
end, 'maven classpath failure')
contains('maven classpath failure keeps compile output', panel_text(), 'MAVEN_CPFAIL_COMPILE')
contains('maven classpath failure appends unstreamed detail', panel_text(), 'MAVEN_CPFAIL_DETAIL')
contains('maven classpath failure appends summary', panel_text(), '[classpath failed: exit code 3]')
check('maven classpath failure does not launch dap', captured_main['demo.CpFailApp'], nil)
check_true('maven classpath failure notified', has_note('failed to resolve Maven classpath:') and has_note('MAVEN_CPFAIL_DETAIL'))

-- Signal-terminated Maven compile (code 0 + signal 15) is still a failure ----
local maven_term, maven_term_buf = make_maven_root('maven-term', 'demo.TermApp')
write_exec(vim.fs.joinpath(maven_term, 'mvnw'), {
  '#!/bin/sh',
  'printf "%s\\n" "$*" >> "$(dirname "$0")/mvnw.log"',
  'for a in "$@"; do case "$a" in compile) goal=compile;; dependency:build-classpath) goal=classpath;; esac; done',
  'if [ "$goal" = "compile" ]; then',
  '  printf "MAVEN_TERM_START\\n"',
  '  kill -TERM $$',
  '  sleep 2',
  '  exit 0',
  'fi',
  'if [ "$goal" = "classpath" ]; then echo classpath >> "$(dirname "$0")/mvnw.log"; exit 0; fi',
  'exit 0',
})
notes = {}
check_true('signal-terminated launch started', dap_int.run({
  bufnr = maven_term_buf,
  root = maven_term,
  main_class = 'demo.TermApp',
  debug = false,
}))
wait_until(function()
  local run = latest_run('demo.TermApp')
  return run and run.status == 'compile failed' and not run.active
end, 'signal-terminated compile failure')
contains('terminated compile keeps live output', panel_text(), 'MAVEN_TERM_START')
contains('terminated compile reports signal', panel_text(), '[compile failed: signal 15]')
lacks('terminated compile does not report exit code 0', panel_text(), '[compile failed: exit code 0]')
check('terminated compile does not launch dap', captured_main['demo.TermApp'], nil)
check_true('terminated compile notification prioritizes signal', has_note('compilation failed:') and has_note('signal 15'))
local maven_term_log = table.concat(vim.fn.readfile(vim.fs.joinpath(maven_term, 'mvnw.log')), '\n')
lacks('terminated compile skips classpath', maven_term_log, 'dependency:build-classpath')

-- Gradle live compile/classpath streaming -------------------------------------
local gradle_live, gradle_live_buf = make_gradle_root('gradle-live', 'demo.GradleApp')
local gradle_dep_jar = vim.fs.joinpath(tmp, 'gradle-dep.jar')
write(gradle_dep_jar, {})
write_exec(vim.fs.joinpath(gradle_live, 'gradlew'), gradle_live_script(gradle_dep_jar, 'GRADLE_LIVE'))
notes = {}
check_true('gradle main launch started', dap_int.run({
  bufnr = gradle_live_buf,
  root = gradle_live,
  main_class = 'demo.GradleApp',
  debug = false,
}))
wait_until(function()
  local run = latest_run('demo.GradleApp')
  return run and run.status == 'compiling' and panel_text():find('GRADLE_LIVE_START', 1, true) ~= nil
    and panel_text():find('GRADLE_LIVE_STDERR', 1, true) ~= nil
end, 'gradle compile output visible while running')
local gradle_run = latest_run('demo.GradleApp')
check('gradle live run exists', gradle_run ~= nil, true)
check('gradle compile still running while output visible', gradle_run and gradle_run.status, 'compiling')
check('gradle dap not launched before compile completes', captured_main['demo.GradleApp'], nil)
wait_until(function()
  local run = latest_run('demo.GradleApp')
  return run and run.status == 'resolving classpath'
end, 'gradle classpath phase')
check('gradle classpath phase before dap launch', captured_main['demo.GradleApp'], nil)
lacks('gradle classpath output is not streamed into panel', panel_text(), 'GRADLE_CP_SHOULD_NOT_STREAM')
wait_until(function()
  return captured_main['demo.GradleApp'] ~= nil
end, 'gradle dap launch')
wait_until(function()
  local run = latest_run('demo.GradleApp')
  return run and run.status == 'launching'
end, 'gradle launching status')
local gradle_cfg = captured_main['demo.GradleApp']
gradle_run = latest_run('demo.GradleApp')
check('gradle status launching', gradle_run and gradle_run.status, 'launching')
check('gradle launch remains active for next phase', gradle_run and gradle_run.active, true)
contains('gradle panel has start line', panel_text(), 'GRADLE_LIVE_START')
contains('gradle panel has done line', panel_text(), 'GRADLE_LIVE_DONE')
lacks('gradle panel excludes classpath task output', panel_text(), 'GRADLE_CP_SHOULD_NOT_STREAM')
local gradle_log = table.concat(vim.fn.readfile(vim.fs.joinpath(gradle_live, 'gradlew.log')), '\n')
contains('gradle log has compileJava', gradle_log, 'compileJava')
contains('gradle log has classpath task', gradle_log, 'nbLspPrintClasspath')
check_true('gradle config launched', gradle_cfg ~= nil)
if gradle_cfg then
  check('gradle config noDebug', gradle_cfg.noDebug, true)
  check_true('gradle classpath has build classes', vim.tbl_contains(gradle_cfg.classPaths, vim.fs.joinpath(gradle_live, 'build', 'classes', 'java', 'main')))
  check_true('gradle classpath has dependency jar', vim.tbl_contains(gradle_cfg.classPaths, gradle_dep_jar))
end

-- Gradle compile failure diagnostics -----------------------------------------
local gradle_fail, gradle_fail_buf = make_gradle_root('gradle-fail', 'demo.GradleFailApp')
write_exec(vim.fs.joinpath(gradle_fail, 'gradlew'), {
  '#!/bin/sh',
  'printf "%s\\n" "$*" >> "$(dirname "$0")/gradlew.log"',
  'case " $* " in',
  '  *" compileJava "*) printf "GRADLE_FAIL_START\\n"; printf "GRADLE_FAIL_DETAIL\\n" >&2; exit 4;;',
  'esac',
  'exit 0',
})
notes = {}
check_true('gradle failing launch started', dap_int.run({
  bufnr = gradle_fail_buf,
  root = gradle_fail,
  main_class = 'demo.GradleFailApp',
  debug = false,
}))
wait_until(function()
  local run = latest_run('demo.GradleFailApp')
  return run and run.status == 'compile failed' and not run.active
end, 'gradle compile failure')
contains('gradle failure panel has stdout', panel_text(), 'GRADLE_FAIL_START')
contains('gradle failure panel has stderr', panel_text(), 'GRADLE_FAIL_DETAIL')
contains('gradle failure panel summary', panel_text(), '[compile failed: exit code 4]')
check('gradle failed run does not launch dap', captured_main['demo.GradleFailApp'], nil)
check_true('gradle failure diagnostics notified', has_note('compilation failed:') and has_note('GRADLE_FAIL_DETAIL'))

-- Trust gate on denied wrapper owner preserves pre-resolve gate and diagnostics -
local denied_dir = vim.fs.joinpath(tmp, 'denied-owner')
local denied_marker = vim.fs.joinpath(denied_dir, 'ran.txt')
write_exec(vim.fs.joinpath(denied_dir, 'mvnw'), {
  '#!/bin/sh',
  'echo ran > ' .. shq(denied_marker),
  'exit 0',
})
local gate_root, gate_buf = make_maven_root('gate-root', 'demo.GateApp')
vim.uv.fs_symlink(vim.fs.joinpath(denied_dir, 'mvnw'), vim.fs.joinpath(gate_root, 'mvnw'))
activation.set_trust(denied_dir, false)
notes = {}
check_true('gated launch started', dap_int.run({
  bufnr = gate_buf,
  root = gate_root,
  main_class = 'demo.GateApp',
  debug = false,
}))
wait_until(function()
  local run = latest_run('demo.GateApp')
  return run and run.status == 'compile failed' and not run.active
    and panel_text():find('project not trusted', 1, true) ~= nil
end, 'denied wrapper gate failure')
contains('gate failure shown in panel', panel_text(), 'project not trusted')
check('denied wrapper never executed', vim.fn.filereadable(denied_marker), 0)
check('gated launch does not launch dap', captured_main['demo.GateApp'], nil)
check_true('gate failure notified', has_note('project not trusted'))

-- Test workflows remain non-panel and preserve test compile/classpath parsing --
local test_root = vim.fs.joinpath(tmp, 'maven-tests')
vim.fn.mkdir(vim.fs.joinpath(test_root, 'target', 'test-classes', 'demo'), 'p')
write(vim.fs.joinpath(test_root, 'pom.xml'), { '<project/>' })
write(vim.fs.joinpath(test_root, 'src/test/java/demo/AppTest.java'), {
  'package demo;',
  'import org.junit.jupiter.api.Test;',
  'class AppTest {',
  '  @Test',
  '  void greets() {}',
  '}',
})
local test_buf = load_java(vim.fs.joinpath(test_root, 'src/test/java/demo/AppTest.java'))
local console_jar = vim.fs.joinpath(tmp, 'junit-platform-console-standalone.jar')
local main_jar = vim.fs.joinpath(tmp, 'main-only.jar')
write(console_jar, {})
write(main_jar, {})
write_exec(vim.fs.joinpath(test_root, 'mvnw'), {
  '#!/bin/sh',
  'printf "%s\\n" "$*" >> "$(dirname "$0")/mvnw.log"',
  'goal=""',
  'scope=""',
  'out=""',
  'for a in "$@"; do',
  '  case "$a" in',
  '    -Dmdep.outputFile=*) out="${a#-Dmdep.outputFile=}";;',
  '    -DincludeScope=*) scope="${a#-DincludeScope=}";;',
  '    test|test-compile|dependency:build-classpath) goal="$a";;',
  '  esac',
  'done',
  'if [ "$goal" = "test" ]; then printf "Tests run: 1, Failures: 0, Errors: 0\\n"; exit 0; fi',
  'if [ "$goal" = "test-compile" ]; then printf "TEST_COMPILE_OK\\n"; exit 0; fi',
  'if [ "$goal" = "dependency:build-classpath" ]; then',
  '  if [ "$scope" = "test" ]; then printf "%s" ' .. shq(console_jar) .. ' > "$out"; else printf "%s" ' .. shq(main_jar) .. ' > "$out"; fi',
  '  exit 0',
  'fi',
  'exit 0',
})
activation.set_trust(test_root, true)
add_session(test_root)
local runs_before_tests = #panel._state().runs
local captured_before_tests = #captured
notes = {}
local test_ok, test_result
check_true('plain test workflow started', dap_int.run({
  bufnr = test_buf,
  root = test_root,
  test = true,
  debug = false,
  test_class = 'demo.AppTest',
  test_method = 'greets',
  on_complete = function(ok, result)
    test_ok, test_result = ok, result
  end,
}))
wait_until(function()
  return test_ok ~= nil
end, 'plain test workflow completion')
check('plain test workflow passed', test_ok, true)
check_true('plain test workflow result keeps stdout', type(test_result) == 'table' and test_result.stdout:find('Tests run: 1', 1, true) ~= nil)
check('plain test workflow creates no panel run', #panel._state().runs, runs_before_tests)
check('plain test workflow launches no dap', #captured, captured_before_tests)
local test_log = table.concat(vim.fn.readfile(vim.fs.joinpath(test_root, 'mvnw.log')), '\n')
contains('plain test workflow uses test selector', test_log, 'test -Dtest=demo.AppTest#greets')

notes = {}
check_true('debug test workflow started', dap_int.run({
  bufnr = test_buf,
  root = test_root,
  test = true,
  debug = true,
  test_class = 'demo.AppTest',
  test_method = 'greets',
}))
wait_until(function()
  return #captured > captured_before_tests
end, 'debug test workflow attach')
local attach_cfg = captured[#captured]
check('debug test workflow creates no panel run', #panel._state().runs, runs_before_tests)
check('debug test workflow config type', attach_cfg and attach_cfg.type, 'java+')
check('debug test workflow request attach', attach_cfg and attach_cfg.request, 'attach')
check('debug test workflow port string', attach_cfg and type(attach_cfg.port), 'string')
test_log = table.concat(vim.fn.readfile(vim.fs.joinpath(test_root, 'mvnw.log')), '\n')
contains('debug test workflow compiles test classes', test_log, 'test-compile')
contains('debug test workflow requests test-scope classpath', test_log, '-DincludeScope=test')
wait_until(function()
  return vim.fn.filereadable(java_log) == 1
end, 'debug test job spawned')
local java_args = table.concat(vim.fn.readfile(java_log), '\n')
contains('debug test uses ConsoleLauncher', java_args, 'org.junit.platform.console.ConsoleLauncher')
contains('debug test selects requested method', java_args, '--select-method')
for _, fn in pairs(fake_dap.listeners.after.event_terminated) do
  fn({ config = attach_cfg }, {})
end
vim.wait(200, function()
  return next(fake_dap.listeners.after.event_terminated) == nil
end, 10)

-- Concurrent Maven and Gradle launches stay isolated ---------------------------
local iso_maven, iso_maven_buf = make_maven_root('iso-maven', 'demo.IsoMaven')
local iso_maven_jar = vim.fs.joinpath(tmp, 'iso-maven.jar')
write(iso_maven_jar, {})
write_exec(vim.fs.joinpath(iso_maven, 'mvnw'), maven_live_script(iso_maven_jar, 'ISO_MAVEN'))
local iso_gradle, iso_gradle_buf = make_gradle_root('iso-gradle', 'demo.IsoGradle')
local iso_gradle_jar = vim.fs.joinpath(tmp, 'iso-gradle.jar')
write(iso_gradle_jar, {})
write_exec(vim.fs.joinpath(iso_gradle, 'gradlew'), gradle_live_script(iso_gradle_jar, 'ISO_GRADLE'))
check_true('iso maven launch started', dap_int.run({
  bufnr = iso_maven_buf,
  root = iso_maven,
  main_class = 'demo.IsoMaven',
  debug = false,
}))
check_true('iso gradle launch started', dap_int.run({
  bufnr = iso_gradle_buf,
  root = iso_gradle,
  main_class = 'demo.IsoGradle',
  debug = false,
}))
wait_until(function()
  local mr, gr = latest_run('demo.IsoMaven'), latest_run('demo.IsoGradle')
  return mr and gr and mr.status == 'compiling' and gr.status == 'compiling'
    and mr.lines[1] ~= nil and gr.lines[1] ~= nil
end, 'both isolated compiles running')
local current_iso = panel.current_run()
check_true('current panel run is one of the isolated launches', current_iso ~= nil and (current_iso.name == 'demo.IsoMaven' or current_iso.name == 'demo.IsoGradle'))
if current_iso then
  local own = current_iso.name == 'demo.IsoMaven' and 'ISO_MAVEN_START' or 'ISO_GRADLE_START'
  local other = current_iso.name == 'demo.IsoMaven' and 'ISO_GRADLE_START' or 'ISO_MAVEN_START'
  wait_until(function()
    return panel_text():find(own, 1, true) ~= nil
  end, 'current isolated output visible')
  local text = panel_text()
  contains('current panel shows own isolated compile output', text, own)
  lacks('current panel excludes other concurrent launch output', text, other)
end
wait_until(function()
  return captured_main['demo.IsoMaven'] ~= nil and captured_main['demo.IsoGradle'] ~= nil
end, 'isolated launches complete')
wait_until(function()
  local mr, gr = latest_run('demo.IsoMaven'), latest_run('demo.IsoGradle')
  return mr and gr and mr.status == 'launching' and gr.status == 'launching'
end, 'isolated launching statuses')
local iso_m_cfg = captured_main['demo.IsoMaven']
local iso_g_cfg = captured_main['demo.IsoGradle']
check_true('iso maven classpath scoped to maven dep', iso_m_cfg and vim.tbl_contains(iso_m_cfg.classPaths, iso_maven_jar) and not vim.tbl_contains(iso_m_cfg.classPaths, iso_gradle_jar))
check_true('iso gradle classpath scoped to gradle dep', iso_g_cfg and vim.tbl_contains(iso_g_cfg.classPaths, iso_gradle_jar) and not vim.tbl_contains(iso_g_cfg.classPaths, iso_maven_jar))
contains('iso maven log has maven compile', panel.log_text(latest_run('demo.IsoMaven').id), 'ISO_MAVEN_START')
lacks('iso maven log excludes gradle output', panel.log_text(latest_run('demo.IsoMaven').id), 'ISO_GRADLE_START')
contains('iso gradle log has gradle compile', panel.log_text(latest_run('demo.IsoGradle').id), 'ISO_GRADLE_START')
lacks('iso gradle log excludes maven output', panel.log_text(latest_run('demo.IsoGradle').id), 'ISO_MAVEN_START')

vim.notify = orig_notify
panel.close()
vim.fn.delete(tmp, 'rf')

if failures == 0 then
  io.stdout:write(('ALL PASS (%d checks)\n'):format(checks))
  vim.cmd('qa!')
else
  io.stdout:write(('%d/%d checks failed\n'):format(failures, checks))
  vim.cmd('cq!')
end
